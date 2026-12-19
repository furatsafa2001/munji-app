import 'dart:math' as math;

import 'package:munji_app/ai/ai_signal.dart';

// The golden files' comparator rows against the port's, for
// golden_v1_suite.dart and golden_v2_suite.dart (7-5).

/// The tolerance of munji-ai's check for P(ventricular)
/// (export/app_golden.py TOL["p"], _comparator_close).
const double comparatorTolerance = 1e-4;

/// A comparator row as the golden file has it: {"t", "beats": [[peak, p,
/// unlike, plausible], ...]}, and "no_data" when the window has a sample
/// missing.
Map<String, Object?> comparatorJson(ComparatorRow r) => {
  't': r.t,
  'beats': [
    for (final b in r.beats) [b.peak, b.p, b.unlike, b.plausible],
  ],
  if (r.noData != null) 'no_data': r.noData!.name,
};

/// How [got] differs from the golden [want], both lists of rows as
/// [comparatorJson] writes them: the number of rows; each row's t (within
/// 1e-6, munji-ai's time tolerance) and no_data; its peaks exactly, p within
/// [comparatorTolerance], unlike and plausible exactly. No differences when
/// the same. maxDp: the largest |p - the golden p| over the beats compared.
({List<String> diffs, double maxDp}) comparatorDiffs(List want, List got) {
  final diffs = <String>[];
  var maxDp = 0.0;
  if (want.length != got.length) {
    diffs.add('${got.length} rows, expected ${want.length}');
    return (diffs: diffs, maxDp: maxDp);
  }
  for (var i = 0; i < want.length; i++) {
    final w = want[i] as Map, g = got[i] as Map;
    final t = (w['t'] as num).toDouble();
    if (((g['t'] as num).toDouble() - t).abs() > 1e-6) {
      diffs.add('row $i at ${g['t']} s, expected $t s');
      continue;
    }
    if (w['no_data'] != g['no_data']) {
      diffs.add('at $t s: no_data ${g['no_data']}, expected ${w['no_data']}');
    }
    final wb = w['beats'] as List, gb = g['beats'] as List;
    if (wb.length != gb.length) {
      diffs.add('at $t s: ${gb.length} beats, expected ${wb.length}');
      continue;
    }
    for (var k = 0; k < wb.length; k++) {
      final e = wb[k] as List, a = gb[k] as List;
      if (e[0] != a[0]) {
        diffs.add('at $t s: beat $k at ${a[0]}, expected ${e[0]}');
        break;
      }
      final dp = ((a[1] as num) - (e[1] as num)).abs().toDouble();
      maxDp = math.max(maxDp, dp);
      if (!(dp <= comparatorTolerance)) {
        diffs.add('at $t s: beat ${e[0]}: p ${a[1]}, expected ${e[1]}');
      }
      if (e[2] != a[2] || e[3] != a[3]) {
        diffs.add(
          'at $t s: beat ${e[0]}: unlike, plausible ${a[2]}, ${a[3]}; '
          'expected ${e[2]}, ${e[3]}',
        );
      }
    }
  }
  return (diffs: diffs, maxDp: maxDp);
}

/// A case's comparator rows ([comparatorJson]'s) counted: the rows, those
/// with no_data (by cause), the beats (each peak once), of those the unlike
/// ones and the ones not plausible, and the beats in the rows (most beats
/// are in two windows).
({
  int rows,
  Map<String, int> noData,
  int beats,
  int unlike,
  int notPlausible,
  int inRows,
})
comparatorCounts(List rows) {
  final noData = <String, int>{};
  final beats = <int, (bool, bool)>{};
  var inRows = 0;
  for (final r in rows.cast<Map>()) {
    final cause = r['no_data'] as String?;
    if (cause != null) noData[cause] = (noData[cause] ?? 0) + 1;
    for (final b in (r['beats'] as List).cast<List>()) {
      inRows++;
      beats[b[0] as int] = (b[2] as bool, b[3] as bool);
    }
  }
  return (
    rows: rows.length,
    noData: noData,
    beats: beats.length,
    unlike: beats.values.where((v) => v.$1).length,
    notPlausible: beats.values.where((v) => !v.$2).length,
    inRows: inRows,
  );
}
