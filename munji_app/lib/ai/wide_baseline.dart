import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_litert/native.dart';

import 'rate_rules.dart';

/// The wide-baseline model, exports/wide_baseline.tflite of munji-ai: is the
/// patient's own beat wide (a global QRS of 120 ms or more: complete BBB,
/// paced)? The patient's wide template in (201 samples at 250 Hz, R at
/// index 75), prepared by [prep] (float32 [1, 1, 201]); P(wide) out (float32
/// [1], 0 to 1). munji_ai/models/wide_baseline.py, exports/wide_baseline.json.
///
/// It runs on LiteRT's classic Interpreter, on the CPU with no delegate
/// asked for, one template per call, as ShockableNet does.
///
/// Not here: where the template comes from (the patch-on template's 10 s
/// stretch, which needs the beat detector) and the decision layer's
/// set_baseline.
class WideBaseline {
  WideBaseline.fromBuffer(Uint8List model)
    : _interpreter = Interpreter.fromBuffer(model) {
    try {
      _check(_interpreter.getInputTensor(0), const [
        1,
        1,
        templateSamples,
      ], 'input');
      _check(_interpreter.getOutputTensor(0), const [1], 'output');
    } catch (_) {
      _interpreter.close();
      rethrow;
    }
  }

  static const String asset = 'assets/models/wide_baseline.tflite';

  /// The template's length: models/wide_baseline.py W (0.30 s before R to
  /// 0.50 s after, at 250 Hz).
  static const int templateSamples = 201;

  /// models/wide_baseline.py CLIP.
  static const double clip = 4.0;

  /// exports/wide_baseline.json decision.threshold (the checkpoint's, set on
  /// PTB-XL folds 1 to 8 before fold 9 was seen): wide when P(wide) is
  /// strictly above it.
  static const double threshold = 0.5655781030654907;

  /// The model from the app's assets.
  static Future<WideBaseline> fromAsset() async {
    final data = await rootBundle.load(asset);
    return WideBaseline.fromBuffer(
      data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
    );
  }

  final Interpreter _interpreter;
  final Float32List _out = Float32List(1);

  /// models/wide_baseline.prep for one template: c = t - median(t), then
  /// clip(c / max(max(c) - min(c), 1e-9), -4, 4), in float64, as float32.
  static Float32List prep(List<double> template) {
    if (template.length != templateSamples) {
      throw ArgumentError(
        'a template is $templateSamples samples, not ${template.length}',
      );
    }
    final m = npMedian(template);
    var hi = double.negativeInfinity, lo = double.infinity;
    final c = Float64List(templateSamples);
    for (var i = 0; i < templateSamples; i++) {
      final v = template[i] - m;
      c[i] = v;
      if (v > hi) hi = v;
      if (v < lo) lo = v;
    }
    final s = pyMax(hi - lo, 1e-9);
    final out = Float32List(templateSamples);
    for (var i = 0; i < templateSamples; i++) {
      out[i] = (c[i] / s).clamp(-clip, clip);
    }
    return out;
  }

  /// P(wide) for one prepared template; its float32 values go in as they
  /// are.
  double run(Float32List input) {
    if (input.length != templateSamples) {
      throw ArgumentError(
        'an input is $templateSamples values, not ${input.length}',
      );
    }
    _interpreter
        .getInputTensor(0)
        .setTo(
          input.buffer.asUint8List(input.offsetInBytes, input.lengthInBytes),
        );
    _interpreter.invoke();
    _interpreter.getOutputTensor(0).copyTo(_out);
    return _out[0];
  }

  /// exports/wide_baseline.json decision: P(wide) > threshold, strictly.
  static bool isWide(double p) => p > threshold;

  void close() => _interpreter.close();

  static void _check(Tensor t, List<int> shape, String what) {
    if (t.type != TensorType.float32 || !_sameShape(t.shape, shape)) {
      throw StateError(
        'wide baseline $what: ${t.type} ${t.shape}, expected float32 $shape',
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
