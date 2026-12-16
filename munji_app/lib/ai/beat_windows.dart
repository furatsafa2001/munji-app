import 'dart:typed_data';

/// One input to the beat model before it is normalised: the filtered samples
/// [start, end), a sample index from the stream's first final sample.
class BeatWindow {
  const BeatWindow(this.start, this.end, this.samples);

  final int start;
  final int end;
  final Float64List samples;
}

/// The beat model's windows from the filtered signal, as munji-ai's
/// reference cuts them: munji_ai/inference/app_reference.py, _tick and
/// _beat_window.
///
/// The window [E - [windowSamples], E) is cut once sample E - 1 is final,
/// for every E >= [windowSamples] with (E - [windowSamples]) a multiple of
/// [strideSamples]: 20 s every 10 s at 250 samples/s. It takes the same
/// filtered samples as GateFramer, and gives the same windows, in order,
/// whatever the size of each push. A new stream starts from a new
/// BeatWindower or [reset]. A gap does not reset it: as app_reference.py,
/// the sample grid goes on and a window with missing samples gives a
/// no_data row (stage 2c). reset() is for a new session only.
class BeatWindower {
  /// BEAT_LEN in app_reference.py: config.window_samples("beat").
  static const int windowSamples = 5000;

  /// BEAT_STRIDE in app_reference.py: config.stride_samples("beat").
  static const int strideSamples = 2500;

  final Float64List _ring = Float64List(windowSamples);
  int _n = 0;

  /// Takes the next filtered samples (StreamFilter's push and flush output)
  /// and returns the windows they complete, if any.
  List<BeatWindow> push(Float64List filtered) {
    final out = <BeatWindow>[];
    for (var i = 0; i < filtered.length; i++) {
      _ring[_n % windowSamples] = filtered[i];
      _n++;
      if (_n >= windowSamples && (_n - windowSamples) % strideSamples == 0) {
        final w = Float64List(windowSamples);
        final oldest = _n % windowSamples;
        w.setRange(0, windowSamples - oldest, _ring, oldest);
        w.setRange(windowSamples - oldest, windowSamples, _ring);
        out.add(BeatWindow(_n - windowSamples, _n, w));
      }
    }
    return out;
  }

  /// Back to a new BeatWindower's state, for a new stream.
  void reset() => _n = 0;
}

/// Whether a beat window goes to the model, and the mean it was judged on.
class BeatUsable {
  const BeatUsable(this.mean, this.usable);

  /// The mean P(usable) of the gate blocks inside the window; null when no
  /// block is inside it.
  final double? mean;
  final bool usable;
}

/// One beat: [centre], a sample index in the window, and the class's name.
class BeatEvent {
  const BeatEvent(this.centre, this.name);

  final int centre;
  final String name;
}

/// The beat model's decision and post-processing, as munji-ai has them.
class BeatPost {
  /// The gate's block, QLEN in app_reference.py (GateFramer.blockSamples).
  static const int blockSamples = 1250;

  /// config.GATE_MIN_P["morphology"]: the line the window's mean P(usable)
  /// must reach for the beat model to run.
  static const double morphologyLine = 0.90;

  /// config.GATE_MIN_P["rhythm"]: the line for ShockableNet's, the rate's
  /// and RhythmNet's windows (app_reference.py _shockable).
  static const double rhythmLine = 0.6;

  /// config.BEAT_CLASSES, the model's output order.
  static const List<String> classes = ['background', 'N', 'PAC', 'PVC'];

  /// config.BEAT_MIN_REGION_MS (60 ms) at config.TARGET_FS (250 samples/s),
  /// rounded as clean_mask rounds it: a run shorter than this is dropped.
  static const int minRegionSamples = 15;

  /// app_reference.py _usable and export/app_golden.py window_mean: the
  /// gate's P(usable) of the blocks from start ~/ [blockSamples] to
  /// end ~/ [blockSamples] (end not in), as many as [p5] has. Usable when
  /// there is one or more, every one is finite, and their mean reaches
  /// [line] ([morphologyLine], the beat model's, unless another is given).
  /// The mean is summed in order, as numpy sums fewer than eight values,
  /// then divided by their count.
  static BeatUsable judge(
    List<double> p5,
    int start,
    int end, {
    double line = morphologyLine,
  }) {
    final from = (start < 0 ? 0 : start) ~/ blockSamples;
    var to = end ~/ blockSamples;
    if (to > p5.length) to = p5.length;
    if (to <= from) return const BeatUsable(null, false);
    var sum = 0.0;
    var finite = true;
    for (var k = from; k < to; k++) {
      sum += p5[k];
      if (!p5[k].isFinite) finite = false;
    }
    final mean = sum / (to - from);
    return BeatUsable(mean, finite && mean >= line);
  }

  /// The class of each sample: np.argmax over the last axis of the model's
  /// output ([classes].length values a sample, in order). On a tie the
  /// lowest index wins, and a NaN wins at once, as numpy's argmax does.
  static Uint8List argmax(Float32List probs) {
    final c = classes.length;
    final n = probs.length ~/ c;
    final out = Uint8List(n);
    for (var i = 0; i < n; i++) {
      var best = 0;
      var top = probs[i * c];
      if (!top.isNaN) {
        for (var k = 1; k < c; k++) {
          final v = probs[i * c + k];
          if (v.isNaN) {
            best = k;
            break;
          }
          if (v > top) {
            top = v;
            best = k;
          }
        }
      }
      out[i] = best;
    }
    return out;
  }

  /// munji_ai/models/beat_segmenter.py clean_mask: each run of one class
  /// other than background (0) shorter than [minRegionSamples] becomes
  /// background. Runs are judged one by one, touching runs of two classes
  /// too. Returns a new mask.
  static Uint8List cleanMask(Uint8List mask) {
    final out = Uint8List.fromList(mask);
    final n = out.length;
    var i = 0;
    while (i < n) {
      final c = out[i];
      if (c == 0) {
        i++;
        continue;
      }
      var j = i;
      while (j < n && out[j] == c) {
        j++;
      }
      if (j - i < minRegionSamples) out.fillRange(i, j, 0);
      i = j;
    }
    return out;
  }

  /// munji_ai/train/train_beat.py mask_to_events: one beat per run of one
  /// class other than background, at (first + end) ~/ 2 with end not in the
  /// run. The mask here comes from [argmax], so it holds 0 to 3 only.
  static List<BeatEvent> events(Uint8List mask) {
    final out = <BeatEvent>[];
    final n = mask.length;
    var i = 0;
    while (i < n) {
      final c = mask[i];
      if (c == 0) {
        i++;
        continue;
      }
      var j = i;
      while (j < n && mask[j] == c) {
        j++;
      }
      out.add(BeatEvent((i + j) ~/ 2, classes[c]));
      i = j;
    }
    return out;
  }

  /// At each sample, the gap between the two largest values, in float32 as
  /// numpy subtracts float32 (export/app_golden.py margin_keeping). Two
  /// equal largest values give 0.
  static Float32List gaps(Float32List probs) {
    final c = classes.length;
    final n = probs.length ~/ c;
    final out = Float32List(n);
    for (var i = 0; i < n; i++) {
      var a = double.negativeInfinity, b = double.negativeInfinity;
      for (var k = 0; k < c; k++) {
        final v = probs[i * c + k];
        if (v > a) {
          b = a;
          a = v;
        } else if (v > b) {
          b = v;
        }
      }
      out[i] = a - b;
    }
    return out;
  }

  /// export/app_golden.py margin_keeping: the smallest of [gaps] in the
  /// window, the beat model's smallest argmax margin.
  static double margin(Float32List probs) {
    var least = double.infinity;
    for (final g in gaps(probs)) {
      if (g < least) least = g;
    }
    return least;
  }
}
