import 'dart:typed_data';

/// One input to the quality gate: the block of filtered samples from [start]
/// (a sample index from the stream's first final sample), normalised.
class GateFrame {
  const GateFrame(this.start, this.input);

  final int start;
  final Float32List input;
}

/// The quality gate's inputs from the filtered signal, as munji-ai's
/// reference makes them: munji_ai/inference/app_reference.py, _gate_blocks.
///
/// - Blocks of [blockSamples] (5 s at 250 samples/s) on a grid from sample
///   0; a block is made once its last sample is final, and only whole blocks
///   are made, so a stream of n samples gives n ~/ [blockSamples].
/// - Each block alone through [normalize], then to float32.
///
/// One frame comes out per block, in order, whatever the size of each push.
/// A new stream starts from a new GateFramer or [reset]. A gap does not
/// reset it: as app_reference.py, the filter starts again after a gap, a
/// block with a sample missing runs no model, and the sample numbering
/// goes on (lib/ai/ai_timeline.dart). reset() is for a new session only.
class GateFramer {
  /// QLEN in app_reference.py.
  static const int blockSamples = 1250;

  /// IQR to sigma for a normal distribution, munji_ai/data/preprocess.py.
  static const double iqrToSigma = 1.349;

  /// normalize's eps, munji_ai/data/preprocess.py.
  static const double eps = 1e-8;

  final Float64List _block = Float64List(blockSamples);
  int _filled = 0;
  int _next = 0;

  /// Takes the next filtered samples (StreamFilter's push and flush output)
  /// and returns the frames of the blocks they complete, if any.
  List<GateFrame> push(Float64List filtered) {
    final out = <GateFrame>[];
    var i = 0;
    while (i < filtered.length) {
      final take = blockSamples - _filled < filtered.length - i
          ? blockSamples - _filled
          : filtered.length - i;
      _block.setRange(_filled, _filled + take, filtered, i);
      _filled += take;
      i += take;
      if (_filled == blockSamples) {
        out.add(GateFrame(_next, normalize(_block)));
        _next += blockSamples;
        _filled = 0;
      }
    }
    return out;
  }

  /// Back to a new GateFramer's state, for a new stream.
  void reset() {
    _filled = 0;
    _next = 0;
  }

  /// munji_ai/data/preprocess.py normalize, then float32:
  /// (x - median(x)) / ((q75 - q25) / [iqrToSigma] + [eps]), in double.
  ///
  /// The median and the quartiles are numpy's (np.median, and np.percentile
  /// with its default "linear" method) step by step, on the sorted samples s
  /// of n: the median is the mean of the middle two for an even n; a
  /// quartile at q sits at (n - 1) * q between s[i] and s[i + 1], with t its
  /// fraction, and is s[i] + (s[i + 1] - s[i]) * t for t below 0.5, or
  /// s[i + 1] - (s[i + 1] - s[i]) * (1 - t) from 0.5 on (numpy's _lerp).
  /// Each value then goes to float32 to the nearest, as numpy's
  /// astype(np.float32) does.
  static Float32List normalize(Float64List x) {
    final n = x.length;
    final s = Float64List.fromList(x)..sort();
    final med = n.isOdd ? s[n ~/ 2] : (s[n ~/ 2 - 1] + s[n ~/ 2]) / 2;
    final q75 = _quantile(s, 0.75);
    final q25 = _quantile(s, 0.25);
    final scale = (q75 - q25) / iqrToSigma;
    final out = Float32List(n);
    for (var j = 0; j < n; j++) {
      out[j] = (x[j] - med) / (scale + eps);
    }
    return out;
  }

  /// [normalize] with no float32 step: the same arithmetic, value for
  /// value, in double, so each value to float32 is [normalize]'s. The VF/VT
  /// namer reads this: app_reference.py _shockable passes it pp.normalize's
  /// float64 z, not the model's float32 input.
  static Float64List normalize64(Float64List x) {
    final n = x.length;
    final s = Float64List.fromList(x)..sort();
    final med = n.isOdd ? s[n ~/ 2] : (s[n ~/ 2 - 1] + s[n ~/ 2]) / 2;
    final q75 = _quantile(s, 0.75);
    final q25 = _quantile(s, 0.25);
    final scale = (q75 - q25) / iqrToSigma;
    final out = Float64List(n);
    for (var j = 0; j < n; j++) {
      out[j] = (x[j] - med) / (scale + eps);
    }
    return out;
  }

  static double _quantile(Float64List s, double q) {
    final at = (s.length - 1) * q;
    final i = at.floor();
    final t = at - i;
    if (i + 1 >= s.length) return s[s.length - 1];
    final a = s[i], b = s[i + 1];
    final d = b - a;
    return t >= 0.5 ? b - d * (1 - t) : a + d * t;
  }
}
