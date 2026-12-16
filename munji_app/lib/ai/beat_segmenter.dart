import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_litert/native.dart';

/// The beat model, exports/beat_segmenter.tflite of munji-ai: one
/// normalised 20 s window in (a window of lib/ai/beat_windows.dart through
/// GateFramer.normalize, float32 [1, 5000]), the probability of each class
/// at each sample out (float32 [1, 5000, 4], in the order of
/// BeatPost.classes: background, N, PAC, PVC).
///
/// It runs on LiteRT's classic Interpreter, on the CPU with no delegate
/// asked for, one window per call, as munji-ai's TFLite backend runs it
/// (munji_ai/inference/app_reference.py). The decision and the
/// post-processing are in BeatPost.
class BeatSegmenter {
  BeatSegmenter.fromBuffer(Uint8List model)
    : _interpreter = Interpreter.fromBuffer(model) {
    try {
      _check(_interpreter.getInputTensor(0), const [1, windowSamples], 'input');
      _check(_interpreter.getOutputTensor(0), const [
        1,
        windowSamples,
        classCount,
      ], 'output');
    } catch (_) {
      _interpreter.close();
      rethrow;
    }
  }

  static const String asset = 'assets/models/beat_segmenter.tflite';

  /// The input's length: BeatWindower.windowSamples.
  static const int windowSamples = 5000;

  /// The output's classes a sample: BeatPost.classes.length.
  static const int classCount = 4;

  /// The model from the app's assets.
  static Future<BeatSegmenter> fromAsset() async {
    final data = await rootBundle.load(asset);
    return BeatSegmenter.fromBuffer(
      data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
    );
  }

  final Interpreter _interpreter;

  /// The probabilities for one window, [classCount] a sample, sample by
  /// sample; the window's float32 values go in as they are.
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
    final out = Float32List(windowSamples * classCount);
    _interpreter.getOutputTensor(0).copyTo(out);
    return out;
  }

  void close() => _interpreter.close();

  static void _check(Tensor t, List<int> shape, String what) {
    if (t.type != TensorType.float32 || !_sameShape(t.shape, shape)) {
      throw StateError(
        'beat model $what: ${t.type} ${t.shape}, expected float32 $shape',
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
