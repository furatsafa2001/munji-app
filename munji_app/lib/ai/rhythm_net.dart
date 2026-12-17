import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_litert/native.dart';

import 'beat_windows.dart';

/// RhythmNet, exports/rhythm_net.tflite of munji-ai: one normalised 30 s
/// window in (GateFramer.normalize of the filtered samples, float32
/// [1, 7500]), P(NSR, AF, OTHER) out (float32 [1, 3], in that order,
/// exports/rhythm_net.json "output").
///
/// It runs on LiteRT's classic Interpreter, on the CPU with no delegate
/// asked for, one window per call, as munji-ai's TFLite backend runs it
/// (munji_ai/inference/app_reference.py, _rhythm). It runs on every
/// window, usable or not: the gate does not hold it back. The decision on
/// P(AF) (exports/rhythm_net.json: 0.6, 4 of 6) is not here.
class RhythmNet {
  RhythmNet.fromBuffer(Uint8List model)
    : _interpreter = Interpreter.fromBuffer(model) {
    try {
      _check(_interpreter.getInputTensor(0), const [1, windowSamples], 'input');
      _check(_interpreter.getOutputTensor(0), const [1, classes], 'output');
    } catch (_) {
      _interpreter.close();
      rethrow;
    }
  }

  static const String asset = 'assets/models/rhythm_net.tflite';

  /// The input's length: RhythmWindower.windowSamples.
  static const int windowSamples = 7500;

  /// The output's length: P(NSR), P(AF), P(OTHER).
  static const int classes = 3;

  /// The model from the app's assets.
  static Future<RhythmNet> fromAsset() async {
    final data = await rootBundle.load(asset);
    return RhythmNet.fromBuffer(
      data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
    );
  }

  final Interpreter _interpreter;

  /// P(NSR), P(AF), P(OTHER) for one window, a new list each call; the
  /// window's float32 values go in as they are.
  Float32List run(Float32List window) {
    if (window.length != windowSamples) {
      throw ArgumentError(
        'a window is $windowSamples samples, not ${window.length}',
      );
    }
    final bytes = window.buffer.asUint8List(
      window.offsetInBytes,
      window.lengthInBytes,
    );
    _interpreter.getInputTensor(0).setTo(bytes);
    _interpreter.invoke();
    final out = Float32List(classes);
    _interpreter.getOutputTensor(0).copyTo(out);
    return out;
  }

  void close() => _interpreter.close();

  static void _check(Tensor t, List<int> shape, String what) {
    if (t.type != TensorType.float32 || !_sameShape(t.shape, shape)) {
      throw StateError(
        'rhythm net $what: ${t.type} ${t.shape}, expected float32 $shape',
      );
    }
  }

  static bool _sameShape(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }
}

/// RhythmNet's windows, as app_reference.py cuts them: 30 s of filtered
/// samples ending every 15 s. The window [E - 7500, E) comes once E
/// samples have come, when E >= 7500 and (E - 7500) % 3750 == 0; its time
/// is t = E / 250 s.
///
/// The same ring as [BeatWindower], with RhythmNet's sizes, and the same
/// window type. A new stream starts from a new RhythmWindower or [reset].
/// A gap does not reset it: as app_reference.py, the sample grid goes on and
/// a window with missing samples gives a no_data row (stage 2c). reset() is
/// for a new session only.
class RhythmWindower {
  /// RHYTHM_LEN in app_reference.py: config.window_samples("rhythm").
  static const int windowSamples = RhythmNet.windowSamples;

  /// RHYTHM_STRIDE in app_reference.py: config.stride_samples("rhythm").
  static const int strideSamples = 3750;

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

  /// Back to a new RhythmWindower's state, for a new session.
  void reset() => _n = 0;
}
