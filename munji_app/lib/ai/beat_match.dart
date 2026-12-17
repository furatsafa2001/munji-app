import 'dart:math' as math;
import 'dart:typed_data';

import 'rate_rules.dart';

// munji_ai/rules/beat_match.py: the beat window's sizes, the best
// correlation of a beat with a template over the shifts, and "alike".
// munji-ai's code is the reference: where this file and it differ, this file
// is wrong.
//
// Only what the rate engine's P-wave check needs (7-6a: p_wave.dart). Not
// here yet: the template itself (Template, first_template, calibrations,
// stretch_template, dominant_template), beat_windows, match, unlike,
// match_either, TemplateUpdater and TemplateGuard (7-6b and 7-7).

/// beat_match.PRE_SEC: the beat window, before R.
const double preSec = 0.10;

/// beat_match.POST_SEC: the beat window, after R.
const double postSec = 0.10;

/// beat_match.LAG_SEC: the alignment search, either side.
const double lagSec = 0.04;

/// beat_match.ALIKE_C: alike keeps the template's shape, a correlation of
/// this or more (a measurement constant, experiments/template_wct.py).
const double alikeC = 0.90;

/// beat_match.SIZE_FACTOR: a size outside half to twice the template's is
/// not the same beat.
const double sizeFactor = 2.0;

/// beat_match.sizes: (samples before R, the beat's length, the alignment
/// lag) at [fs], each int(round(seconds x fs)), Python's round; (25, 51, 10)
/// at 250.
({int pre, int len, int lag}) sizes(int fs) {
  final pre = pyRound(preSec * fs);
  final post = pyRound(postSec * fs);
  final lag = pyRound(lagSec * fs);
  return (pre: pre, len: pre + post + 1, lag: lag);
}

/// beat_match.best_corr for one beat, with_shift: the best Pearson
/// correlation of [tpl] with each stretch of [ext] as long as it (ext.length
/// - tpl.length + 1 shifts), and the shift where it is found. The first one
/// wins a tie (numpy's argmax); a NaN wins, the first one (numpy's max and
/// argmax).
///
/// Each stretch and the template go through [_z]; the correlation is the
/// sum of their products. numpy's `w @ t` adds those through BLAS (gemv),
/// whose order of the additions is not numpy's own and differs between
/// machines; here they are added in order, so a correlation can differ from
/// munji-ai's in its last bit. The rate engine's test checks the decisions
/// it leads to (test/ai_port/rate_engine_port_test.dart).
(double, int) bestCorr(List<double> ext, List<double> tpl) {
  final n = tpl.length;
  final t = _z(tpl, 0, n);
  var best = double.nan;
  var at = -1;
  for (var k = 0; k + n <= ext.length; k++) {
    final w = _z(ext, k, n);
    var c = 0.0;
    for (var i = 0; i < n; i++) {
      c += w[i] * t[i];
    }
    if (at < 0 || (!best.isNaN && (c.isNaN || c > best))) {
      best = c;
      at = k;
    }
  }
  return (best, at < 0 ? 0 : at);
}

/// beat_match.alike for one beat: the template's shape ([alikeC] or more)
/// and size (half to twice). NaN (no template, or no room): never alike.
bool alike(double shape, double size, [double c = alikeC]) =>
    shape >= c && size >= 1.0 / sizeFactor && size <= sizeFactor;

/// beat_match._z of a[start:start + n]: a - mean(a), over sqrt(sum((a -
/// mean(a))^2)), or over infinity when that is 0; the mean and the sum
/// pairwise as numpy's ([npMean], [npSum]). Not template_comparator's _z,
/// which adds 1e-9.
Float64List _z(List<double> a, int start, int n) {
  final m = npMean(a, start, start + n);
  final d = Float64List(n);
  final sq = Float64List(n);
  for (var i = 0; i < n; i++) {
    d[i] = a[start + i] - m;
    sq[i] = d[i] * d[i];
  }
  final norm = math.sqrt(npSum(sq));
  final by = norm > 0 ? norm : double.infinity;
  for (var i = 0; i < n; i++) {
    d[i] = d[i] / by;
  }
  return d;
}
