import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_litert/native.dart';

/// The quality gate model, exports/quality_gate.tflite of munji-ai: one
/// normalised 5 s block in (a frame of lib/ai/gate_frames.dart, float32
/// [1, 1250]), p_usable out (float32 [1], 0 to 1).
///
/// It runs on LiteRT's classic Interpreter, on the CPU with no delegate
/// asked for, one frame per call, as munji-ai's TFLite backend runs it
/// (munji_ai/inference/app_reference.py). The decision lines on p_usable are
/// not here.
class QualityGate {
  QualityGate.fromBuffer(Uint8List model)
    : _interpreter = Interpreter.fromBuffer(model) {
    try {
      _check(_interpreter.getInputTensor(0), const [1, frameSamples], 'input');
      _check(_interpreter.getOutputTensor(0), const [1], 'output');
    } catch (_) {
      _interpreter.close();
      rethrow;
    }
  }

  static const String asset = 'assets/models/quality_gate.tflite';

  /// The input's length: GateFramer.blockSamples.
  static const int frameSamples = 1250;

  /// The model from the app's assets.
  static Future<QualityGate> fromAsset() async {
    final data = await rootBundle.load(asset);
    return QualityGate.fromBuffer(
      data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
    );
  }

  final Interpreter _interpreter;
  final Float32List _out = Float32List(1);

  /// p_usable for one frame; the frame's float32 values go in as they are.
  double run(Float32List frame) {
    if (frame.length != frameSamples) {
      throw ArgumentError(
        'a frame is $frameSamples samples, not ${frame.length}',
      );
    }
    final bytes = frame.buffer.asUint8List(
      frame.offsetInBytes,
      frame.lengthInBytes,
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
        'quality gate $what: ${t.type} ${t.shape}, expected float32 $shape',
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
