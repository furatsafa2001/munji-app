import 'dart:typed_data';

import 'beat_match.dart' as bm;
import 'rate_rules.dart';

// munji_ai/rules/p_wave.py: the patient's own P wave, as the phone keeps it
// (PWave, to_dict and from_dict), and the P-wave check the detector runs on
// each candidate (is_p; qrs_detect.P_WAVE_CHECK, on). munji-ai's code is the
// reference: where this file and it differ, this file is wrong.
//
// Not here: learning the P wave at patch-on (learn, from_signal), which
// comes with the patch-on template, later.

/// p_wave.P_HALF_SEC: the P template is 120 ms in all, as a normal P wave
/// lasts under 120 ms (Chen et al., Circ Arrhythm Electrophysiol 2022).
const double pHalfSec = 0.06;

/// p_wave.P_VERSION: the stored form's version.
const int pVersion = 1;

/// p_wave.PWave: the patient's P wave and QRS from patch-on, at [fs]: [p] is
/// pLen(fs) samples centred on the P wave's peak, [qrs] beat_match's
/// template (100 ms either side of R); the P peak comes [beforeRSec] before
/// R.
class PWave {
  PWave({
    required this.p,
    required this.qrs,
    required this.fs,
    required this.beforeRSec,
    required this.start,
    required this.end,
  });

  /// PWave.from_dict: back from [toJson]. Refuses another version, lengths
  /// that do not fit fs (p not pLen(fs), qrs not sizes(fs).len samples), or
  /// a value that is not finite (a null is NaN, as numpy reads it).
  factory PWave.fromJson(Map<String, dynamic> d) {
    if (d['version'] != pVersion) {
      throw FormatException(
        'P wave version ${d['version']}, expected $pVersion',
      );
    }
    final fs = (d['fs'] as num).toInt();
    final p = _floats(d['p'] as List);
    final q = _floats(d['qrs'] as List);
    if (p.length != pLen(fs) ||
        q.length != bm.sizes(fs).len ||
        !p.every((v) => v.isFinite) ||
        !q.every((v) => v.isFinite)) {
      throw FormatException(
        'a P wave of ${p.length} and a QRS of ${q.length} samples do not fit '
        'fs $fs',
      );
    }
    return PWave(
      p: p,
      qrs: q,
      fs: fs,
      beforeRSec: (d['before_r_sec'] as num).toDouble(),
      start: (d['start'] as num).toDouble(),
      end: (d['end'] as num).toDouble(),
    );
  }

  final Float64List p;
  final Float64List qrs;
  final int fs;
  final double beforeRSec;
  final double start;
  final double end;

  /// PWave.to_dict: a JSON-ready form to keep on the phone.
  Map<String, Object> toJson() => {
    'version': pVersion,
    'fs': fs,
    'before_r_sec': beforeRSec,
    'start': start,
    'end': end,
    'p': [...p],
    'qrs': [...qrs],
  };

  static Float64List _floats(List v) => Float64List.fromList([
    for (final e in v) e == null ? double.nan : (e as num).toDouble(),
  ]);
}

/// p_wave.p_len: the P template's length in samples at [fs], 2
/// int(round(P_HALF_SEC x fs)) + 1; 31 at 250.
int pLen(int fs) => 2 * pyRound(pHalfSec * fs) + 1;

/// p_wave.fit: (correlation, size) of [x] around sample [r] against [tpl]:
/// tpl's length starting [pre] samples before r, the best correlation over
/// shifts of up to [lag] either way (beat_match.best_corr), and the peak to
/// peak size at that shift over tpl's. (NaN, NaN) when it does not fit
/// inside x.
(double, double) fit(
  List<double> x,
  int r,
  List<double> tpl,
  int pre,
  int lag,
) {
  final n = tpl.length;
  final a = r - pre - lag;
  if (a < 0 || a + n + 2 * lag > x.length) return (double.nan, double.nan);
  final ext = x.sublist(a, a + n + 2 * lag);
  final (c, k) = bm.bestCorr(ext, tpl);
  return (c, _ptp(ext, k, n) / pyMax(_ptp(tpl, 0, n), 1e-12));
}

/// p_wave.is_p at 250 samples/s: the wave at sample [r] is the patient's P
/// wave, alike the P template (beat_match.alike) and more like it than like
/// the QRS template. False with no P wave, or where either does not fit
/// inside [x]. Throws if [pw] is not at 250 samples/s.
bool isP(List<double> x, int r, PWave? pw) {
  if (pw == null) return false;
  if (pw.fs != targetFs) {
    throw ArgumentError('P wave at ${pw.fs} Hz, signal at $targetFs Hz');
  }
  final s = bm.sizes(targetFs);
  final (cp, sp) = fit(x, r, pw.p, (pw.p.length - 1) ~/ 2, s.lag);
  if (!bm.alike(cp, sp)) return false;
  final (cq, _) = fit(x, r, pw.qrs, s.pre, s.lag);
  return cq.isFinite && cp > cq;
}

/// numpy's ptp of a[start:start + n]: its largest value less its smallest.
double _ptp(List<double> a, int start, int n) {
  var hi = a[start], lo = a[start];
  for (var i = start + 1; i < start + n; i++) {
    if (a[i] > hi) hi = a[i];
    if (a[i] < lo) lo = a[i];
  }
  return hi - lo;
}
