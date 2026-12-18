import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;

import 'rate_rules.dart';

// munji_ai/rules/beat_match.py: the beat window's sizes, the best
// correlation of a beat with a template over the shifts, and "alike" (7-6a,
// for the rate engine's P-wave check: p_wave.dart); the patient's template
// at patch-on (7-4: Template, first_template, calibrations,
// stretch_template, dominant_template, beat_windows); match and unlike
// (7-7a, for the SVT tracker: fast_narrow.dart). munji-ai's code is the
// reference: where this file and it differ, this file is wrong.
//
// Not here: match_either, TemplateUpdater and TemplateGuard. Their switches
// are off in munji-ai (config.TEMPLATE_UPDATE, qrs_detect.TEMPLATE_GUARD).

/// beat_match.PRE_SEC: the beat window, before R.
const double preSec = 0.10;

/// beat_match.POST_SEC: the beat window, after R.
const double postSec = 0.10;

/// beat_match.LAG_SEC: the alignment search, either side.
const double lagSec = 0.04;

/// beat_match.ALIKE_C: alike keeps the template's shape, a correlation of
/// this or more (a measurement constant, experiments/template_wct.py).
const double alikeC = 0.90;

/// beat_match.UNLIKE_C: unlike has lost the template's shape, a correlation
/// under this.
const double unlikeC = 0.60;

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

// ------------------------------------------------- the patch-on template (7-4)
// beat_match.py's beat_windows, stretch_template, dominant_template,
// calibrations, Template and first_template, for patch-on
// (lib/ai/patch_on.dart) and the P wave (p_wave.dart learn). match and
// unlike are below (7-7a); match_either, TemplateUpdater and TemplateGuard
// are not here (the header says why).

/// beat_match.CAL_SEC: the calibration stretch, in seconds.
const double calSec = 10.0;

/// beat_match.CAL_BPM: the calibration stretch's rate, from lo to hi bpm.
const ({double lo, double hi}) calBpm = (lo: 40.0, hi: 100.0);

/// beat_match.CAL_MIN_BEATS.
const int calMinBeats = 6;

/// beat_match.CAL_MATCH: "one shape", a correlation of this or more ...
const double calMatch = 0.90;

/// beat_match.CAL_SHARE: ... for this share of the beats with the median
/// beat (taken at once) ...
const double calShare = 0.80;

/// beat_match.CAL_DOMINANT: ... or for this share of them with the main
/// shape.
const double calDominant = 0.60;

/// beat_match.TEMPLATE_VERSION: the stored form's version.
const int templateVersion = 1;

/// Called with every beat and template [bestCorrEach] compares, before it
/// does; null in the app. For a test that looks at how close the
/// correlations come to a decision.
@visibleForTesting
void Function(List<double> ext, List<double> tpl)? corrWatch;

/// beat_match.best_corr with_shift on many beats: [bestCorr] of each row
/// of [ext] with [tpl], in order; (r, k) as numpy gives them.
({Float64List r, Int32List k}) bestCorrEach(
  List<List<double>> ext,
  List<double> tpl,
) {
  final r = Float64List(ext.length);
  final k = Int32List(ext.length);
  for (var i = 0; i < ext.length; i++) {
    corrWatch?.call(ext[i], tpl);
    final (c, at) = bestCorr(ext[i], tpl);
    r[i] = c;
    k[i] = at;
  }
  return (r: r, k: k);
}

/// beat_match.beat_windows: the [peaks] kept and, for each, the
/// sizes(fs).len + 2 lag samples of [x] from pre + lag before it (the beat
/// window plus room to shift it). Beats too close to either end of x are
/// dropped.
({List<int> peaks, List<Float64List> ext}) beatWindows(
  List<double> x,
  List<int> peaks,
  int fs,
) {
  final s = sizes(fs);
  final n = s.len + 2 * s.lag;
  final p = <int>[];
  final ext = <Float64List>[];
  for (final q in peaks) {
    if (q - s.pre - s.lag >= 0 && q - s.pre + s.len + s.lag <= x.length) {
      p.add(q);
      ext.add(Float64List(n)..setRange(0, n, x, q - s.pre - s.lag));
    }
  }
  return (peaks: p, ext: ext);
}

/// beat_match.stretch_template: the stretch's median beat if [calShare] of
/// its beats match it at [calMatch] or more, else null. [ext] as
/// [beatWindows] gives it; [len] and [lag] as [sizes].
Float64List? stretchTemplate(List<Float64List> ext, int len, int lag) {
  if (ext.length < calMinBeats) return null;
  final med = _columnMedian(ext, List.filled(ext.length, lag), len);
  final c = bestCorrEach(ext, med);
  final good = [
    for (var i = 0; i < ext.length; i++)
      if (c.r[i] >= calMatch) i,
  ];
  if (good.length / ext.length < calShare) return null;
  return _columnMedian(
    [for (final i in good) ext[i]],
    [for (final i in good) c.k[i]],
    len,
  );
}

/// beat_match.dominant_template: the median of the stretch's main shape if
/// it holds [calDominant] of the beats, else null. The main shape is the
/// beat that most beats match at [calMatch] or more (ties: the one they
/// match best, the first of equals); a stretch that [stretchTemplate]
/// accepts is taken as it would be.
Float64List? dominantTemplate(List<Float64List> ext, int len, int lag) {
  final n = ext.length;
  if (n < calMinBeats) return null;
  final quick = stretchTemplate(ext, len, lag);
  if (quick != null) return quick;
  final rows = [
    for (var i = 0; i < n; i++)
      bestCorrEach(ext, Float64List.sublistView(ext[i], lag, lag + len)).r,
  ];
  // (R >= CAL_MATCH).sum(axis=1) + 1e-3 * R.mean(axis=1), its argmax
  final score = [
    for (final r in rows)
      r.where((v) => v >= calMatch).length + 1e-3 * npMean(r),
  ];
  final m = _argmax(score);
  final good = [
    for (var j = 0; j < n; j++)
      if (rows[m][j] >= calMatch) j,
  ];
  if (good.length < calMinBeats || good.length / n < calDominant) return null;
  final sel = [for (final j in good) ext[j]];
  final c = bestCorrEach(sel, Float64List.sublistView(ext[m], lag, lag + len));
  return _columnMedian(sel, c.k, len);
}

/// One [calSec] stretch that qualifies: from [start] to [end] seconds, and
/// its template.
typedef Calibration = ({double start, double end, Float64List waveform});

/// beat_match.calibrations: (stretches, counts): every [calSec] stretch,
/// counted from t = 0, that qualifies by rate and shape; and how many
/// stretches there were, how many had the rate, how many also one shape.
/// [t]: each beat's time in seconds (sorted); [ext]: [beatWindows]' samples
/// for those beats.
///
/// The stretches' edges are numpy's arange(0.0, t[-1] + calSec, calSec):
/// ceil((t[-1] + calSec) / calSec) of them, the k-th k x calSec; each beat
/// goes to a stretch by searchsorted ([bisectLeft]).
(List<Calibration>, Map<String, int>) calibrations(
  List<double> t,
  List<Float64List> ext,
  int fs,
) {
  final s = sizes(fs);
  final out = <Calibration>[];
  final n = {'stretches': 0, 'rate': 0, 'shape': 0};
  if (t.length < calMinBeats) return (out, n);
  final count = ((t.last + calSec - 0.0) / calSec).ceil();
  final edges = [for (var k = 0; k < count; k++) 0.0 + k * calSec];
  final idx = [for (final e in edges) bisectLeft(t, e)];
  n['stretches'] = edges.length - 1;
  for (var k = 0; k < edges.length - 1; k++) {
    final i = idx[k], j = idx[k + 1];
    if (j - i < calMinBeats || t[j - 1] <= t[i]) continue;
    final bpm = 60.0 * (j - i - 1) / (t[j - 1] - t[i]);
    if (!(calBpm.lo <= bpm && bpm <= calBpm.hi)) continue;
    n['rate'] = n['rate']! + 1;
    final tpl = dominantTemplate(ext.sublist(i, j), s.len, s.lag);
    if (tpl != null) {
      n['shape'] = n['shape']! + 1;
      out.add((start: edges[k], end: edges[k + 1], waveform: tpl));
    }
  }
  return (out, n);
}

/// beat_match.Template: the patient's own beat, sizes(fs).len samples at
/// [fs], learnt from [start] to [end] seconds after the patch went on (or
/// after the search's start).
class Template {
  Template({
    required this.waveform,
    required this.fs,
    required this.start,
    required this.end,
  });

  /// Template.from_dict: back from [toJson]. Refuses another version, a
  /// length that does not fit fs, or a value that is not finite (a null is
  /// NaN, as numpy reads it): a stored template the code cannot read is
  /// not used.
  factory Template.fromJson(Map<String, dynamic> d) {
    if (d['version'] != templateVersion) {
      throw FormatException(
        'template version ${d['version']}, expected $templateVersion',
      );
    }
    final fs = (d['fs'] as num).toInt();
    final w = Float64List.fromList([
      for (final e in d['waveform'] as List)
        e == null ? double.nan : (e as num).toDouble(),
    ]);
    if (w.length != sizes(fs).len || !w.every((v) => v.isFinite)) {
      throw FormatException(
        'template of ${w.length} samples does not fit fs $fs',
      );
    }
    return Template(
      waveform: w,
      fs: fs,
      start: (d['start'] as num).toDouble(),
      end: (d['end'] as num).toDouble(),
    );
  }

  final Float64List waveform;
  final int fs;
  final double start;
  final double end;

  /// Template.to_dict: a JSON-ready form to keep on the phone.
  Map<String, Object> toJson() => {
    'version': templateVersion,
    'fs': fs,
    'start': start,
    'end': end,
    'waveform': [...waveform],
  };
}

/// beat_match.first_template: the patch-on template, the first stretch of
/// [calibrations] that does not overlap any (start s, end s) of [blocked];
/// null when there is none.
Template? firstTemplate(
  List<double> t,
  List<Float64List> ext,
  int fs, [
  List<(double, double)> blocked = const [],
]) {
  final (cal, _) = calibrations(t, ext, fs);
  for (final c in cal) {
    if (!blocked.any((b) => b.$1 < c.end && c.start < b.$2)) {
      return Template(waveform: c.waveform, fs: fs, start: c.start, end: c.end);
    }
  }
  return null;
}

// ------------------------------------------------- match and unlike (7-7a)
// beat_match.py's match and unlike, for the SVT tracker (fast_narrow.dart).

/// beat_match.match: (shape, size) of every row of [ext] (as [beatWindows]
/// gives them) against [tpl]: the best correlation over the shifts
/// ([bestCorrEach]), and the peak to peak of the beat at that shift over
/// the template's, the latter at least 1e-9 (Python's max). NaN for every
/// beat when there is no template. A template at another fs throws, as
/// Python does.
({Float64List shape, Float64List size}) match(
  List<List<double>> ext,
  Template? tpl,
  int fs,
) {
  final n = ext.length;
  if (tpl == null || n == 0) {
    return (
      shape: Float64List(n)..fillRange(0, n, double.nan),
      size: Float64List(n)..fillRange(0, n, double.nan),
    );
  }
  if (tpl.fs != fs) {
    throw ArgumentError('template at ${tpl.fs} Hz, beats at $fs Hz');
  }
  final len = sizes(fs).len;
  final c = bestCorrEach(ext, tpl.waveform);
  final by = pyMax(_ptp(tpl.waveform, 0, tpl.waveform.length), 1e-9);
  final size = Float64List(n);
  for (var i = 0; i < n; i++) {
    size[i] = _ptp(ext[i], c.k[i], len) / by;
  }
  return (shape: c.r, size: size);
}

/// beat_match.unlike for one beat: has lost the template's shape (under
/// [c]) or size (outside half to twice). NaN (no template): never unlike.
bool unlike(double shape, double size, [double c = unlikeC]) =>
    shape < c || size < 1.0 / sizeFactor || size > sizeFactor;

/// numpy's ptp of a[start:start + n]: the largest less the smallest; a NaN
/// gives NaN.
double _ptp(List<double> a, int start, int n) {
  var hi = a[start], lo = a[start];
  for (var i = start + 1; i < start + n; i++) {
    hi = math.max(hi, a[i]);
    lo = math.min(lo, a[i]);
  }
  return hi - lo;
}

/// numpy's median over axis 0 of each row's [len] samples from its shift:
/// rows[i][shift[i] + j] for column j ([npMedian]).
Float64List _columnMedian(List<List<double>> rows, List<int> shift, int len) {
  final out = Float64List(len);
  final col = List<double>.filled(rows.length, 0.0);
  for (var j = 0; j < len; j++) {
    for (var i = 0; i < rows.length; i++) {
      col[i] = rows[i][shift[i] + j];
    }
    out[j] = npMedian(col);
  }
  return out;
}

/// numpy's argmax: the first of the largest; a NaN wins, the first one.
int _argmax(List<double> a) {
  var at = 0;
  for (var i = 1; i < a.length; i++) {
    if (a[at].isNaN) break;
    if (a[i].isNaN || a[i] > a[at]) at = i;
  }
  return at;
}
