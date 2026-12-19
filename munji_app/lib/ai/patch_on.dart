import 'dart:math' as math;
import 'dart:typed_data';

import 'beat_match.dart' as bm;
import 'p_wave.dart' as pw;
import 'qrs_detect.dart' show ampHalfMs, detectQrs;
import 'rate_rules.dart';
import 'wide_baseline.dart' show WideBaseline;

// The patient's template at patch-on: munji_ai/data/template_pairs.py
// (detect_all, templates_from_signal, patient_qrs_mv, wide_sizes) and the
// search app_reference.py runs at each tick (_patch_on, and the part of
// _resume that starts it again). munji-ai's code is the reference: where
// this file and it differ, this file is wrong.
//
// The record also keeps the SVT tracker's own template (tracker_template,
// 7-7b), which AiSignal sets from the tracker's template event.
//
// Not here: the decision layer's calls (on_patch_template, set_baseline).
// The comparator and the SVT tracker run in AiSignal (7-5, 7-7b).

/// template_pairs.DETECT_WIN_SEC: detect_all's windows, in seconds.
const double detectWinSec = 40.0;

/// template_pairs.DETECT_EDGE_SEC: each window's edge whose peaks the next
/// or the last window keeps.
const double detectEdgeSec = 1.0;

/// template_pairs.TEMPLATE_SEARCH_SEC: how long the search goes on.
const double templateSearchSec = 1800.0;

/// template_pairs.WIDE_PRE_SEC and WIDE_POST_SEC: the wide template, before
/// and after R.
const double widePreSec = 0.30, widePostSec = 0.50;

/// template_pairs.wide_sizes: (samples before R, the wide template's
/// length, the alignment lag) at [fs]; (75, 201, 10) at 250.
({int pre, int len, int lag}) wideSizes(int fs) {
  final pre = pyRound(widePreSec * fs);
  return (
    pre: pre,
    len: pre + pyRound(widePostSec * fs) + 1,
    lag: pyRound(bm.lagSec * fs),
  );
}

/// template_pairs.detect_all: the detector (qrs_detect.detect_qrs as
/// rate_engine.detect_beats calls it, with no P wave) over 40 s windows of
/// [x] up to [end] samples (all of x when null); each window keeps the
/// peaks of its middle 38 s (x's own edges excepted), so the windows' kept
/// parts tile x. Sorted, no repeats. At 250 samples/s only, as the
/// detector.
List<int> detectAll(Float64List x, int fs, {int? end}) {
  if (fs != targetFs) {
    throw ArgumentError('detect_all at $fs Hz: the detector is at $targetFs');
  }
  final n = end == null ? x.length : math.min(x.length, end);
  final w = (detectWinSec * fs).toInt(), e = (detectEdgeSec * fs).toInt();
  final step = w - 2 * e;
  final out = <int>{};
  var lo = 0;
  while (lo < n) {
    final hi = math.min(n, lo + w);
    final (p, _) = detectQrs(Float64List.sublistView(x, lo, hi));
    final keepLo = lo == 0 ? lo : lo + e;
    final keepHi = hi >= n ? hi : hi - e;
    for (final q in p) {
      final at = q + lo;
      if (at >= keepLo && at < keepHi) out.add(at);
    }
    if (hi >= n) break;
    lo += step;
  }
  return out.toList()..sort();
}

/// template_pairs.patient_qrs_mv: the patient's QRS size, peak to valley in
/// mV, on the wide template: over +/- qrs_detect's ampHalfMs around its R
/// (widePreSec into it), as the detector reads every beat. Null without a
/// template.
double? patientQrsMv(List<double>? wide, int fs) {
  if (wide == null) return null;
  final r = pyRound(widePreSec * fs);
  final half = math.max(1, (ampHalfMs / 1000.0 * fs).toInt());
  final lo = math.max(0, r - half), hi = math.min(wide.length, r + half + 1);
  if (hi <= lo) return null;
  var top = wide[lo], bottom = wide[lo];
  for (var i = lo + 1; i < hi; i++) {
    if (wide[i] > top) top = wide[i];
    if (wide[i] < bottom) bottom = wide[i];
  }
  return top - bottom;
}

/// template_pairs.templates_from_signal: (Template, wide template) from
/// [x], as the app makes them at patch-on: the first qualifying 10 s
/// stretch within [searchSec] (all of x when null), outside the [blocked]
/// (start, end) spans in seconds; or (null, null).
({bm.Template? tpl, Float64List? wide}) templatesFromSignal(
  Float64List x,
  int fs, [
  List<(double, double)> blocked = const [],
  double? searchSec,
]) {
  const none = (tpl: null, wide: null);
  final peaks = detectAll(
    x,
    fs,
    end: searchSec == null ? null : (searchSec * fs).toInt(),
  );
  final w = bm.beatWindows(x, peaks, fs);
  if (w.peaks.length < bm.calMinBeats) return none;
  final t = [for (final p in w.peaks) p / fs];
  final tpl = bm.firstTemplate(t, w.ext, fs, blocked);
  if (tpl == null) return none;
  final idx = [
    for (var i = 0; i < t.length; i++)
      if (t[i] >= tpl.start && t[i] < tpl.end) i,
  ];
  final c = bm.bestCorrEach([for (final i in idx) w.ext[i]], tpl.waveform);
  final ws = wideSizes(fs);
  final lag = bm.sizes(fs).lag;
  final centres = [
    for (var j = 0; j < idx.length; j++)
      if (c.r[j] >= bm.calMatch) w.peaks[idx[j]] + (c.k[j] - lag),
  ];
  final ok = [
    for (final a in centres)
      if (a - ws.pre >= 0 && a - ws.pre + ws.len <= x.length) a,
  ];
  if (ok.isEmpty) return none;
  final wide = Float64List(ws.len);
  final col = List<double>.filled(ok.length, 0.0);
  for (var j = 0; j < ws.len; j++) {
    for (var i = 0; i < ok.length; i++) {
      col[i] = x[ok[i] - ws.pre + j];
    }
    wide[j] = npMedian(col);
  }
  return (tpl: tpl, wide: wide);
}

/// What a search found: the template, the wide template and the P wave
/// (null when there is no clear one), on the search's own signal (their
/// times from its start).
typedef PatchOnFound = ({bm.Template tpl, Float64List wide, pw.PWave? pWave});

/// The patch-on search of one measurement, as app_reference.py runs it
/// (_patch_on, and _resume): its state, and its record (patch_on: found,
/// searches, searched_to, searched_from, measurement, t, stretch, qrs_mv,
/// p_wide, wide, p_wave, tracker_template; [toJson]).
///
/// At each tick e it searches x[seg0:L], L = seg0 + min(tileLen + tile x
/// tileStep, searchEnd), once L <= e and no sample of it is missing: 40 s,
/// then every 38 s more, up to 30 min. The last second is blocked, except
/// in the last search. It stops at the first template, or after the last
/// search. After a gap in the same measurement the search starts again
/// after it ([resumeAt]); a new measurement starts a new PatchOnSearch.
class PatchOnSearch {
  /// [measurement]: the measurement's number, null for the first one (as
  /// the record has it); [from]: its first sample.
  PatchOnSearch({this.measurement, int from = 0}) : _seg0 = from;

  /// TILE_LEN: int(round(DETECT_WIN_SEC x fs)).
  static const int tileLen = 10000;

  /// TILE_STEP: TILE_LEN - 2 int(round(DETECT_EDGE_SEC x fs)).
  static const int tileStep = 9500;

  /// SEARCH_END: int(round(TEMPLATE_SEARCH_SEC x fs)).
  static const int searchEnd = 450000;

  /// EDGE_SEC: DETECT_EDGE_SEC.
  static const double edgeSec = detectEdgeSec;

  static const int fs = targetFs;

  final int? measurement;
  int _tile = 0;
  int _seg0;
  bool _searching = true;

  bool found = false;
  int searches = 0;
  double? searchedTo;
  double? searchedFrom;
  double? t;
  (double, double)? stretch;
  double? qrsMv;
  double? pWide;
  bool? wide;
  bool? pWave;

  /// The SVT tracker's template in this measurement (app_reference.py
  /// patch_on["tracker_template"]): its stretch on the timeline and the time
  /// of its template event, in seconds; set by AiSignal, null until then.
  ({double start, double end, double t})? trackerTemplate;

  /// Still searching.
  bool get searching => _searching;

  /// The samples the next search reads, [start, end) on the timeline (L1);
  /// null when it no longer searches.
  ({int start, int end})? get nextSearch => _searching
      ? (
          start: _seg0,
          end: _seg0 + math.min(tileLen + _tile * tileStep, searchEnd),
        )
      : null;

  /// _resume in the same measurement: the samples came back at [start]
  /// after a gap; a search not over starts again from there.
  void resumeAt(int start) {
    if (_searching) {
      _tile = 0;
      _seg0 = start;
    }
  }

  /// _patch_on at tick [e]: [x] the filtered signal so far (up to at least
  /// sample e), its first sample sample [xStart]; [missing] whether a
  /// sample of [start, end) is missing, [pWideOf] the wide baseline's
  /// P(wide) of a wide template. What it found, or null. A search that
  /// would read a sample before [xStart]: a StateError.
  PatchOnFound? tick(
    int e,
    Float64List x,
    bool Function(int start, int end) missing,
    double Function(Float64List wide) pWideOf, {
    int xStart = 0,
  }) {
    if (!_searching) return null;
    final span = math.min(tileLen + _tile * tileStep, searchEnd);
    final end = _seg0 + span;
    if (end > e || missing(_seg0, end)) return null;
    if (_seg0 < xStart) {
      throw StateError(
        'patch-on reads sample $_seg0, before the signal kept (from '
        'sample $xStart)',
      );
    }
    _tile++;
    final last = span >= searchEnd;
    final blocked = last
        ? const <(double, double)>[]
        : [(span / fs - edgeSec, double.infinity)];
    final seg = Float64List.sublistView(x, _seg0 - xStart, end - xStart);
    final r = templatesFromSignal(seg, fs, blocked);
    searches++;
    searchedTo = end / fs;
    if (_seg0 != 0) searchedFrom = _seg0 / fs;
    if (r.tpl == null || r.wide == null) {
      if (last) _searching = false;
      return null;
    }
    _searching = false;
    final p = pw.fromSignal(seg, fs, blocked);
    final pw0 = pWideOf(r.wide!);
    final off = _seg0 / fs;
    found = true;
    t = e / fs;
    stretch = (r.tpl!.start + off, r.tpl!.end + off);
    qrsMv = patientQrsMv(r.wide, fs);
    pWide = pw0;
    wide = WideBaseline.isWide(pw0);
    pWave = p != null;
    return (tpl: r.tpl!, wide: r.wide!, pWave: p);
  }

  /// The record, as app_reference.py's patch_on (JSON-ready).
  Map<String, Object?> toJson() => {
    'found': found,
    'searches': searches,
    if (measurement != null) 'measurement': measurement,
    if (searchedTo != null) 'searched_to': searchedTo,
    if (searchedFrom != null) 'searched_from': searchedFrom,
    if (found) ...{
      't': t,
      'stretch': [stretch!.$1, stretch!.$2],
      'qrs_mv': qrsMv,
      'p_wide': pWide,
      'wide': wide,
      'p_wave': pWave,
    },
    if (trackerTemplate case final tt?)
      'tracker_template': [tt.start, tt.end, tt.t],
  };
}
