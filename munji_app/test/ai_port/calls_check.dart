import 'package:flutter_test/flutter_test.dart' hide test;
import 'package:munji_app/ai/ai_calls.dart';
import 'package:munji_app/ai/ai_signal.dart';
import 'package:munji_app/ai/beat_windows.dart' show BeatPost;
import 'package:munji_app/ai/decision_layer.dart';

import 'golden_test_timeout.dart';
import 'patch_on_check.dart' show goldenClose;

// The decision layer's stages of munji-ai's golden files (8-5): calls,
// alerts, recordings, report and rate, in the golden files' form, and the
// comparison of export/app_golden.py compare on them, for
// golden_v1_suite.dart and golden_v2_suite.dart; alertRows for
// decision_port_test.dart too.

/// export/app_golden_v2.py alert_rows: [t, kind, severity, source, at,
/// caregiver, advice, audience, cause]; [at] each alert's (AppAlert.at), or
/// null for every alert when not given (the decision layer's own alerts).
List<List<Object?>> alertRows(List<Alert> alerts, [List<double>? at]) => [
  for (var i = 0; i < alerts.length; i++)
    [
      alerts[i].t,
      alerts[i].kind,
      alerts[i].severity,
      alerts[i].source,
      at?[i],
      alerts[i].evidence['caregiver'],
      alerts[i].evidence['advice'],
      alerts[i].evidence['audience'],
      alerts[i].evidence['cause'],
    ],
];

/// The alerts of [calls] as alertRows, each with its at.
List<List<Object?>> callAlertRows(AiCalls calls) => alertRows(
  [for (final a in calls.alerts) a.alert],
  [for (final a in calls.alerts) a.at],
);

/// export/app_golden.py answers' calls: [t, name, held], held as the trace
/// gives it, by (t, name) (the last such call's), null for a call the trace
/// does not hold.
List<List<Object?>> callRows(List<AiCall> calls) {
  final held = <(double, String), bool>{};
  for (final c in calls) {
    if (c.held != null) held[(c.t, c.name)] = c.held!;
  }
  return [
    for (final c in calls) [c.t, c.name, held[(c.t, c.name)]],
  ];
}

/// export/app_golden.py answers' recordings: [at, t, start, end, reason,
/// shadow_name].
List<List<Object?>> recordingRows(List<AiRecording> recordings) => [
  for (final r in recordings)
    [
      r.at,
      r.request.t,
      r.request.start,
      r.request.end,
      r.request.reason,
      r.request.shadowName,
    ],
];

/// export/app_golden.py answers' rate rows (app_reference.py _rate and
/// _rate_no_data's trace, with the window's mean): t, usable, lead_off,
/// the findings' kinds, beats (the report's n_beats), p_wave, no_data where
/// a sample is missing (no findings, 0 beats then), and mean.
List<Map<String, Object?>> rateRows(List<RateRow> rows) => [
  for (final r in rows)
    {
      't': r.t,
      'usable': r.usable,
      'lead_off': r.leadOff,
      'findings': [for (final f in r.report?.findings ?? const []) f.kind],
      'beats': r.report?.nBeats ?? 0,
      'p_wave': r.pWave,
      if (r.noData != null) 'no_data': r.noData!.name,
      'mean': r.mean,
    },
];

/// export/app_golden.py _off: [g] not [e] within [tol], absolute; a value
/// known on one side only is off, not known on both is not.
bool goldenOff(Object? e, Object? g, double tol) {
  double known(Object? v) => v is num ? v.toDouble() : double.nan;
  final a = known(e), b = known(g);
  if (a.isNaN || b.isNaN) return a.isNaN != b.isNaN;
  return (a - b).abs() > tol;
}

/// The decision layer's stages of one case ([got], the port's) against the
/// golden file's ([want]), as export/app_golden.py compare:
/// - calls, recordings and report: _close within [tol];
/// - alerts: as many, t and at within [tol] (_off), every other field the
///   same;
/// - rate: as many rows, the same keys, t within [tol] (_off) and mean
///   within [tol] (_close), usable the same unless either mean is within
///   [nearLine] of the rate's line (config.GATE_MIN_P["rhythm"],
///   BeatPost.rhythmLine; counted in exempt), every other key (lead_off,
///   findings, beats, p_wave, no_data) the same.
/// [maxMean]: the largest |mean - the golden's| of the rate rows.
({List<String> diffs, int exempt, double maxMean}) callsDiffs(
  Map want,
  Map got, {
  required double tol,
  required double nearLine,
}) {
  final diffs = <String>[];
  var exempt = 0;
  var maxMean = 0.0;
  for (final stage in ['calls', 'recordings', 'report']) {
    if (!goldenClose(want[stage], got[stage], tol)) {
      diffs.add(_firstOff(stage, want[stage], got[stage], tol));
    }
  }
  final wa = want['alerts'] as List, ga = got['alerts'] as List;
  if (wa.length != ga.length) {
    diffs.add('alerts: ${ga.length}, expected ${wa.length}: $ga');
  }
  for (var k = 0; k < wa.length && k < ga.length; k++) {
    final e = wa[k] as List, g = ga[k] as List;
    var same = e.length == g.length;
    for (var j = 0; same && j < e.length; j++) {
      same = j == 0 || j == 4 ? !goldenOff(e[j], g[j], tol) : e[j] == g[j];
    }
    if (!same) diffs.add('alert $k: $g, expected $e');
  }
  final wr = want['rate'] as List, gr = got['rate'] as List;
  if (wr.length != gr.length) {
    diffs.add('rate: ${gr.length} rows, expected ${wr.length}');
  }
  bool near(Object? mean) =>
      mean is num && (mean - BeatPost.rhythmLine).abs() < nearLine;
  for (var k = 0; k < wr.length && k < gr.length; k++) {
    final e = wr[k] as Map, g = gr[k] as Map;
    final keys = e.keys.toSet();
    if (keys.length != g.keys.length || !keys.containsAll(g.keys)) {
      diffs.add('rate row $k: keys ${g.keys}, expected ${e.keys}');
      continue;
    }
    final m = e['mean'], gm = g['mean'];
    if (m is num && gm is num && (m - gm).abs() > maxMean) {
      maxMean = (m - gm).abs().toDouble();
    }
    for (final key in keys) {
      final bool same;
      if (key == 't') {
        same = !goldenOff(e[key], g[key], tol);
      } else if (key == 'mean') {
        same = goldenClose(e[key], g[key], tol);
      } else {
        same = goldenClose(e[key], g[key], 0.0);
        if (!same && key == 'usable' && (near(m) || near(gm))) {
          exempt++;
          continue;
        }
      }
      if (!same) {
        diffs.add('rate at ${e['t']} s: $key ${g[key]}, expected ${e[key]}');
      }
    }
  }
  return (diffs: diffs, exempt: exempt, maxMean: maxMean);
}

/// Where two values first differ, for a message.
String _firstOff(String path, Object? a, Object? b, double tol) {
  if (a is List && b is List && a.length == b.length) {
    for (var i = 0; i < a.length; i++) {
      if (!goldenClose(a[i], b[i], tol)) {
        return _firstOff('$path[$i]', a[i], b[i], tol);
      }
    }
  }
  if (a is Map && b is Map && a.length == b.length) {
    for (final k in a.keys) {
      if (!goldenClose(a[k], b[k], tol)) {
        return _firstOff('$path.$k', a[k], b[k], tol);
      }
    }
  }
  return '$path: $b, expected $a';
}

/// One case's expected calls (null: not stated), alerts (kind, t, at) and
/// recording requests (null: not stated).
typedef CallsExpected = ({
  int? calls,
  List<(String, double, double)> alerts,
  int? recordings,
});

/// The expected totals over every case: calls, calls with held true, calls
/// by name (null: not stated), alerts, recording requests, and the cases
/// whose report is the golden file's.
typedef CallsTotals = ({
  int calls,
  int held,
  Map<String, int>? byName,
  int alerts,
  int recordings,
  int cases,
});

/// A test [title] after every case's: each case's calls, alerts and
/// recording requests ([port], written by the case's test) printed and
/// checked against [table], and the totals against [totals] when every
/// case ran ([only] empty); the report of each against the golden file's
/// within 1e-6. [rate]: the rate rows' usable left out near the line and
/// the largest |mean - the golden's|, printed.
void callsSummary(
  Map<String, Map<String, dynamic>> port,
  List<Map<String, dynamic>> cases, {
  required String title,
  required Map<String, CallsExpected> table,
  required CallsTotals totals,
  required ({int exempt, double maxMean}) Function() rate,
  required Set<String> only,
}) {
  test(title, () {
    var calls = 0, held = 0, alerts = 0, recordings = 0, same = 0;
    final byName = <String, int>{};
    for (final c in cases) {
      final name = c['name'] as String;
      final p = port[name];
      if (p == null) continue;
      final cl = (p['calls'] as List).cast<List>();
      final al = (p['alerts'] as List).cast<List>();
      final rc = (p['recordings'] as List).length;
      final h = cl.where((r) => r[2] == true).length;
      final reportSame = goldenClose(
        (c['expected'] as Map)['report'],
        p['report'],
        1e-6,
      );
      calls += cl.length;
      held += h;
      alerts += al.length;
      recordings += rc;
      if (reportSame) same++;
      for (final r in cl) {
        byName[r[1] as String] = (byName[r[1] as String] ?? 0) + 1;
      }
      final shown = [for (final a in al) '${a[1]} ${a[0]} (${a[4]})'];
      // ignore: avoid_print
      print(
        '$name: ${cl.length} calls ($h held), alerts: '
        '${shown.isEmpty ? 'none' : shown.join('; ')}; $rc recordings; '
        'report ${reportSame ? 'the same' : 'differs'}',
      );
      final want = table[name];
      if (want == null) continue;
      if (want.calls != null) expect(cl.length, want.calls, reason: name);
      if (want.recordings != null) {
        expect(rc, want.recordings, reason: '$name: recordings');
      }
      expect(
        al.length == want.alerts.length &&
            [
              for (var k = 0; k < al.length; k++)
                al[k][1] == want.alerts[k].$1 &&
                    !goldenOff(want.alerts[k].$2, al[k][0], 1e-6) &&
                    !goldenOff(want.alerts[k].$3, al[k][4], 1e-6),
            ].every((ok) => ok),
        isTrue,
        reason: '$name: alerts $shown, expected ${want.alerts}',
      );
    }
    final r = rate();
    // ignore: avoid_print
    print(
      'calls: ${port.length} cases, $calls calls ($held held), $byName; '
      '$alerts alerts, $recordings recordings; report the same in $same; '
      'rate: usable left out near the line ${r.exempt}, largest |mean - '
      "the golden's| ${r.maxMean}",
    );
    if (only.isEmpty) {
      expect(port.length, totals.cases, reason: 'cases');
      expect(
        [calls, held, alerts, recordings, same],
        [
          totals.calls,
          totals.held,
          totals.alerts,
          totals.recordings,
          totals.cases,
        ],
        reason: 'calls, held, alerts, recordings, reports the same',
      );
      if (totals.byName != null) expect(byName, totals.byName);
    }
  });
}
