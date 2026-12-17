import 'dart:typed_data';

/// The AI path's ECG filter on a stream of samples in mV at 250 samples/s,
/// as munji-ai's reference runs it: munji_ai/export/raw_golden.py,
/// StreamFilter, which gives inference.pipeline.app_model_path's numbers.
///
/// One cascade of second-order sections ([sos]): the band-pass 0.5 to 40 Hz
/// (Butterworth, order 4), then the 60 Hz notch.
///
/// - Forward over the samples as they come, from the steady state of the
///   first ([zi] times it); the state carries from one [push] to the next.
/// - Once [blockSamples] + [lookaheadSamples] forward samples wait: back to
///   front over them, from [zi] times the newest of them, and the first
///   [blockSamples] are final. A sample is final [lookaheadSamples] to
///   [lookaheadSamples] + [blockSamples] samples after it comes.
/// - [flush], at the stream's end: the rest, [blockSamples] at a time, each
///   back to front from the last sample.
///
/// Each section runs as scipy.signal.sosfilt runs it (transposed direct
/// form II, the same operations in the same order), in double precision.
/// One sample comes out for every sample in, in order, whatever the size of
/// each push.
///
/// A new stream starts from a new StreamFilter or [reset]; [flush] does not
/// reset. After a gap the AI path flushes it and starts a new one
/// (lib/ai/ai_signal.dart, as app_reference.py).
///
/// The constants are the golden file's "filter"
/// (exports/app_reference_golden.json), copied here because the phone has no
/// golden file; test/ai_port/app_golden_port_test.dart checks them against it
/// bit for bit.
class StreamFilter {
  static const int blockSamples = 125;
  static const int lookaheadSamples = 1000;

  static const List<List<double>> sos = [
    [
      0.02196126343374193,
      0.04392252686748386,
      0.02196126343374193,
      1.0,
      -0.6215552807265685,
      0.1305843533436152,
    ],
    [1.0, 2.0, 1.0, 1.0, -0.8176588707461862, 0.5194597165945802],
    [1.0, -2.0, 1.0, 1.0, -1.976514489017057, 0.9766768504796793],
    [1.0, -2.0, 1.0, 1.0, -1.9904258738606502, 0.990584060251276],
    [
      0.975478390750534,
      -0.12250158988968947,
      0.9754783907505347,
      1.0,
      -0.12250158988968946,
      0.9509567815010682,
    ],
  ];

  static const List<List<double>> zi = [
    [0.15061248227263624, -0.0005741675534109562],
    [0.8110314849071981, -0.33836954862909696],
    [-0.9836052306140391, 0.9836052306140282],
    [-0.0, 0.0],
    [0.0, 0.0],
  ];

  static const int _span = blockSamples + lookaheadSamples;

  // [sos] and [zi] row after row: b0 b1 b2 a0 a1 a2 a section; z0 z1.
  static final Float64List _sosFlat = Float64List.fromList([
    for (final row in sos) ...row,
  ]);
  static final Float64List _ziFlat = Float64List.fromList([
    for (final row in zi) ...row,
  ]);

  final Float64List _forward = Float64List(_ziFlat.length);
  final Float64List _backward = Float64List(_ziFlat.length);
  bool _started = false;

  // Forward output from the first sample not yet final.
  Float64List _waiting = Float64List(2 * _span);
  int _count = 0;

  /// Filters [mv] forward and returns the samples that are now final, if any.
  Float64List push(Float64List mv) {
    if (mv.isEmpty) return Float64List(0);
    if (!_started) {
      for (var j = 0; j < _forward.length; j++) {
        _forward[j] = _ziFlat[j] * mv[0];
      }
      _started = true;
    }
    if (_count + mv.length > _waiting.length) {
      final bigger = Float64List(2 * (_count + mv.length));
      bigger.setRange(0, _count, _waiting);
      _waiting = bigger;
    }
    final s = _sosFlat;
    final z = _forward;
    for (var i = 0; i < mv.length; i++) {
      var x = mv[i];
      for (var c = 0, w = 0; c < s.length; c += 6, w += 2) {
        final y = s[c] * x + z[w];
        z[w] = s[c + 1] * x - s[c + 4] * y + z[w + 1];
        z[w + 1] = s[c + 2] * x - s[c + 5] * y;
        x = y;
      }
      _waiting[_count++] = x;
    }
    if (_count < _span) return Float64List(0);
    final blocks = (_count - _span) ~/ blockSamples + 1;
    final out = Float64List(blocks * blockSamples);
    for (var b = 0; b < blocks; b++) {
      _back(_span, blockSamples, out, b * blockSamples);
      _drop(blockSamples);
    }
    return out;
  }

  /// The samples not yet final, at the stream's end.
  Float64List flush() {
    final out = Float64List(_count);
    var at = 0;
    while (_count > 0) {
      final k = _count < blockSamples ? _count : blockSamples;
      _back(_count, k, out, at);
      _drop(k);
      at += k;
    }
    return out;
  }

  /// Back to a new StreamFilter's state, for a new stream.
  void reset() {
    _started = false;
    _forward.fillRange(0, _forward.length, 0.0);
    _count = 0;
  }

  /// The first [n] waiting samples back to front, from [zi] times the newest
  /// of them; the first [keep] of the result go to [out] from [at].
  void _back(int n, int keep, Float64List out, int at) {
    final s = _sosFlat;
    final z = _backward;
    final newest = _waiting[n - 1];
    for (var j = 0; j < z.length; j++) {
      z[j] = _ziFlat[j] * newest;
    }
    for (var i = n - 1; i >= 0; i--) {
      var x = _waiting[i];
      for (var c = 0, w = 0; c < s.length; c += 6, w += 2) {
        final y = s[c] * x + z[w];
        z[w] = s[c + 1] * x - s[c + 4] * y + z[w + 1];
        z[w + 1] = s[c + 2] * x - s[c + 5] * y;
        x = y;
      }
      if (i < keep) out[at + i] = x;
    }
  }

  void _drop(int k) {
    _waiting.setRange(0, _count - k, _waiting, k);
    _count -= k;
  }
}
