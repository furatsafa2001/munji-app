import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_litert/native.dart';

import 'beat_windows.dart';

/// ShockableNet, exports/shockable_net.tflite of munji-ai: one normalised
/// 5 s window in (GateFramer.normalize of the filtered samples, float32
/// [1, 1250]), P(shockable) out (float32 [1], 0 to 1).
///
/// It runs on LiteRT's classic Interpreter, on the CPU with no delegate
/// asked for, one window per call, as munji-ai's TFLite backend runs it
/// (munji_ai/inference/app_reference.py, _shockable). It runs on every
/// window, usable or not: the gate does not hold it back. The decision on
/// P(shockable) (exports/shockable_net.json: 0.56, 4 of 6) and the VF/VT
/// namer (p_vt) are not here.
class ShockableNet {
  ShockableNet.fromBuffer(Uint8List model)
    : _interpreter = Interpreter.fromBuffer(model) {
    try {
      _check(_interpreter.getInputTensor(0), const [1, windowSamples], 'input');
      _check(_interpreter.getOutputTensor(0), const [1], 'output');
    } catch (_) {
      _interpreter.close();
      rethrow;
    }
  }

  static const String asset = 'assets/models/shockable_net.tflite';

  /// The input's length: ShockableWindower.windowSamples.
  static const int windowSamples = 1250;

  /// The model from the app's assets.
  static Future<ShockableNet> fromAsset() async {
    final data = await rootBundle.load(asset);
    return ShockableNet.fromBuffer(
      data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
    );
  }

  final Interpreter _interpreter;
  final Float32List _out = Float32List(1);

  /// P(shockable) for one window; its float32 values go in as they are.
  double run(Float32List window) {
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
    _interpreter.getOutputTensor(0).copyTo(_out);
    return _out[0];
  }

  void close() => _interpreter.close();

  static void _check(Tensor t, List<int> shape, String what) {
    if (t.type != TensorType.float32 || !_sameShape(t.shape, shape)) {
      throw StateError(
        'shockable net $what: ${t.type} ${t.shape}, expected float32 $shape',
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

/// ShockableNet's windows, as app_reference.py cuts them: 5 s of filtered
/// samples ending every 2.5 s. The window [E - 1250, E) comes once E
/// samples have come, when E >= 1250 and (E - 1250) % 625 == 0; its time is
/// t = E / 250 s.
///
/// The same ring as [BeatWindower], with ShockableNet's sizes, and the same
/// window type. A new stream starts from a new ShockableWindower or [reset].
/// A gap does not reset it: as app_reference.py, the sample grid goes on and
/// a window with missing samples gives a no_data row (stage 2c). reset() is
/// for a new session only.
class ShockableWindower {
  /// SHOCK_LEN in app_reference.py: config.window_samples("shockable").
  static const int windowSamples = ShockableNet.windowSamples;

  /// SHOCK_STRIDE in app_reference.py: config.stride_samples("shockable").
  static const int strideSamples = 625;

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

  /// Back to a new ShockableWindower's state, for a new session.
  void reset() => _n = 0;
}
