import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_litert/native.dart';

import 'rate_rules.dart';

/// The template comparator, exports/template_comparator.tflite of munji-ai:
/// is this beat ventricular, given the patient's own beat? One beat (221
/// samples of the model-path signal in mV, the detected peak at index 85)
/// and the patient's wide template (201 samples, R at index 75) in, prepared
/// by [pairInputs] (float32 [1, 2, 201]: channel 0 the aligned beat,
/// channel 1 the template); P(ventricular) out (float32 [1], 0 to 1).
/// munji_ai/models/template_comparator.py (sizes, _z, align, pair_inputs,
/// size_ratio, plausible), exports/template_comparator.json.
///
/// It runs on LiteRT's classic Interpreter, on the CPU with no delegate
/// asked for, one beat per call, as ShockableNet does.
///
/// Not here: cutting the beats (the beat detector), the wide template
/// itself, and the decision layer's on_template_beats.
class TemplateComparator {
  TemplateComparator.fromBuffer(Uint8List model)
    : _interpreter = Interpreter.fromBuffer(model) {
    try {
      _check(_interpreter.getInputTensor(0), const [1, 2, window], 'input');
      _check(_interpreter.getOutputTensor(0), const [1], 'output');
    } catch (_) {
      _interpreter.close();
      rethrow;
    }
  }

  static const String asset = 'assets/models/template_comparator.tflite';

  // sizes(250) in template_comparator.py: WIDE_PRE_SEC 0.30, WIDE_POST_SEC
  // 0.50, LAG_SEC 0.04 and QRS_HALF_SEC 0.10 at 250 Hz.

  /// Samples before R in the template: round(0.30 * 250).
  static const int pre = 75;

  /// The template's and the input's length: pre + round(0.50 * 250) + 1.
  static const int window = 201;

  /// The alignment band, each way: round(0.04 * 250).
  static const int lag = 10;

  /// The QRS half width used to align and to scale: round(0.10 * 250).
  static const int qrsHalf = 25;

  /// A beat's length: window + 2 lag, the peak at pre + lag.
  static const int beatSamples = window + 2 * lag;

  /// template_comparator.py CLIP: template QRS sizes.
  static const double clip = 8.0;

  /// exports/template_comparator.json decision.threshold (the checkpoint's,
  /// set on the tune patients before val was seen): unlike when
  /// P(ventricular) is strictly above it.
  static const double threshold = 0.8230915069580078;

  /// exports/template_comparator.json size_check.limits[0] (the checkpoint's
  /// info.size_limits: the 0.1% point of the training patients' labelled
  /// beats' size).
  static const double sizeLow = 0.19920911683286296;

  /// exports/template_comparator.json size_check.limits[1] (the 99.9%
  /// point).
  static const double sizeHigh = 5.4296673588107085;

  /// The model from the app's assets.
  static Future<TemplateComparator> fromAsset() async {
    final data = await rootBundle.load(asset);
    return TemplateComparator.fromBuffer(
      data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
    );
  }

  final Interpreter _interpreter;
  final Float32List _out = Float32List(1);

  /// template_comparator.align for one beat: t = template[50:101]; for k = 0
  /// to 20, s_k = beat[50 + k : 101 + k]; k* the k with the largest
  /// sum(z(s_k) * z(t)), the first if tied. The aligned beat
  /// beat[k* : k* + 201] and the shift k* - 10. Sums and means pairwise as
  /// numpy's.
  static ({Float64List aligned, int shift}) align(
    List<double> beat,
    List<double> template,
  ) {
    _length(beat, beatSamples, 'a beat');
    _length(template, window, 'a template');
    const n = 2 * qrsHalf + 1;
    final t = _z(template, pre - qrsHalf, n);
    final prod = Float64List(n);
    var best = 0;
    var top = double.negativeInfinity;
    for (var k = 0; k <= 2 * lag; k++) {
      final s = _z(beat, pre - qrsHalf + k, n);
      for (var i = 0; i < n; i++) {
        prod[i] = s[i] * t[i];
      }
      final r = npSum(prod);
      if (r > top) {
        top = r;
        best = k;
      }
    }
    return (
      aligned: Float64List.fromList(beat.sublist(best, best + window)),
      shift: best - lag,
    );
  }

  /// template_comparator.pair_inputs for one beat: a = aligned -
  /// median(aligned), c = template - median(template), s = max(max(c[50:101])
  /// - min(c[50:101]), 1e-3); channel 0 clip(a / s, -8, 8), channel 1
  /// clip(c / s, -8, 8), in float64, as float32 ([2 x 201], channel 0
  /// first); and the shift.
  static ({Float32List input, int shift}) pairInputs(
    List<double> beat,
    List<double> template,
  ) {
    final (:aligned, :shift) = align(beat, template);
    final ma = npMedian(aligned);
    final mc = npMedian(template);
    final c = Float64List(window);
    var hi = double.negativeInfinity, lo = double.infinity;
    for (var i = 0; i < window; i++) {
      c[i] = template[i] - mc;
      if (i >= pre - qrsHalf && i <= pre + qrsHalf) {
        if (c[i] > hi) hi = c[i];
        if (c[i] < lo) lo = c[i];
      }
    }
    final s = pyMax(hi - lo, 1e-3);
    final out = Float32List(2 * window);
    for (var i = 0; i < window; i++) {
      out[i] = ((aligned[i] - ma) / s).clamp(-clip, clip);
      out[window + i] = (c[i] / s).clamp(-clip, clip);
    }
    return (input: out, shift: shift);
  }

  /// template_comparator.size_ratio for one beat: (max - min of
  /// beat[10:211]) / max(max - min of the template, 1e-9). The raw beat, not
  /// aligned, over the whole template.
  static double sizeRatio(List<double> beat, List<double> template) {
    _length(beat, beatSamples, 'a beat');
    _length(template, window, 'a template');
    return _ptp(beat, lag, window) / pyMax(_ptp(template, 0, window), 1e-9);
  }

  /// template_comparator.plausible with the limits of
  /// exports/template_comparator.json: sizeLow <= ratio <= sizeHigh.
  static bool plausible(double ratio) => ratio >= sizeLow && ratio <= sizeHigh;

  /// P(ventricular) for one prepared pair ([pairInputs]' input); its
  /// float32 values go in as they are.
  double run(Float32List input) {
    _length(input, 2 * window, 'an input');
    _interpreter
        .getInputTensor(0)
        .setTo(
          input.buffer.asUint8List(input.offsetInBytes, input.lengthInBytes),
        );
    _interpreter.invoke();
    _interpreter.getOutputTensor(0).copyTo(_out);
    return _out[0];
  }

  /// exports/template_comparator.json decision: P(ventricular) > threshold,
  /// strictly.
  static bool isUnlike(double p) => p > threshold;

  void close() => _interpreter.close();

  /// template_comparator._z of a[start:start + n]: (a - mean(a)) /
  /// (sqrt(sum((a - mean(a))^2)) + 1e-9), the mean and the sum pairwise as
  /// numpy's (np.mean, np.linalg.norm's add.reduce).
  static Float64List _z(List<double> a, int start, int n) {
    final m = npMean(a, start, start + n);
    final d = Float64List(n);
    final sq = Float64List(n);
    for (var i = 0; i < n; i++) {
      d[i] = a[start + i] - m;
      sq[i] = d[i] * d[i];
    }
    final norm = math.sqrt(npSum(sq)) + 1e-9;
    for (var i = 0; i < n; i++) {
      d[i] /= norm;
    }
    return d;
  }

  static double _ptp(List<double> a, int start, int n) {
    var hi = double.negativeInfinity, lo = double.infinity;
    for (var i = start; i < start + n; i++) {
      if (a[i] > hi) hi = a[i];
      if (a[i] < lo) lo = a[i];
    }
    return hi - lo;
  }

  static void _length(List<double> a, int n, String what) {
    if (a.length != n) {
      throw ArgumentError('$what is $n values, not ${a.length}');
    }
  }

  static void _check(Tensor t, List<int> shape, String what) {
    if (t.type != TensorType.float32 || !_sameShape(t.shape, shape)) {
      throw StateError(
        'template comparator $what: ${t.type} ${t.shape}, expected float32 '
        '$shape',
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
