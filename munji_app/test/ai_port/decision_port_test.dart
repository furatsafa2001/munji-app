import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/ai/decision_layer.dart';
import 'package:munji_app/ai/packet_stream.dart' show GapCause;
import 'package:munji_app/ai/rate_rules.dart';

/// The decision layer's port against munji-ai's decision_golden_v2.json: each
/// case's calls, in order, on a new DecisionLayer, with no model and no
/// signal, and the alert rows of each call written to port_dl.json for
/// munji-ai's checker.
///
///   flutter test test/ai_port/decision_port_test.dart
///
/// then, in munji-ai with its .venv active (-B: no .pyc written there):
///
///   python -B -m munji_ai.export.app_golden_v2 --check-decision APP/build/ai_port/port_dl.json
///
/// (APP: this app's folder, munji_app.)
///
/// MUNJI_DL_GOLDEN  the decision layer's golden file; read where it is,
///                  never copied here (default: munji-ai beside this
///                  repository's folder)
/// MUNJI_DL_OUT     where port_dl.json goes (default:
///                  build/ai_port/port_dl.json)
///
/// Parts 8-1 and 8-2: on_shockable, on_rhythm, on_rate, on_beat_check and
/// flush. Every other call gives [] here, so the checker gives DIFFERS at
/// the first one of them that returned an alert in munji-ai. The calls
/// ported must give back munji-ai's rows: [t, kind, severity, source, at,
/// caregiver, advice, audience, cause] (at: null for the decision layer's
/// own; not compared, as the checker's _rows_no_at), t within 1e-6 s and
/// every other field exactly. At the end of each case, the beat check's
/// counts and the window counts must be those of munji-ai's report for it.
void main() {
  final env = Platform.environment;
  final goldenFile = File(
    env['MUNJI_DL_GOLDEN'] ??
        '../../../munji-ai/exports/decision_golden_v2.json',
  );
  final outFile = File(env['MUNJI_DL_OUT'] ?? 'build/ai_port/port_dl.json');
  // A port_dl.json from an earlier run must never be checked as this run's:
  // removed first, so a run that skips or fails early leaves none.
  if (outFile.existsSync()) outFile.deleteSync();

  if (!goldenFile.existsSync()) {
    test(
      'decision layer golden version 2',
      () {},
      skip: 'no golden file at ${goldenFile.path} (set MUNJI_DL_GOLDEN)',
    );
    return;
  }

  final golden =
      jsonDecode(goldenFile.readAsStringSync()) as Map<String, dynamic>;
  final cases = (golden['cases'] as List).cast<Map<String, dynamic>>();

  // case name -> the alert rows of each call, in order
  final port = <String, List<List<List<Object?>>>>{};
  // the calls ported run, their alerts by kind, those that differ, and the
  // beat check's counts over every case
  var ported = 0, differing = 0;
  final kinds = <String, int>{};
  final beatCheck = <String, int>{};

  tearDownAll(() {
    outFile.parent.createSync(recursive: true);
    outFile.writeAsStringSync(jsonEncode({'cases': port}));
    // ignore: avoid_print
    print('wrote ${outFile.path}: ${port.length} of ${cases.length} cases');
  });

  for (final c in cases) {
    final name = c['name'] as String;

    test(name, () {
      final dl = DecisionLayer();
      final rows = <List<List<Object?>>>[];
      port[name] = rows;
      final bad = <String>[];
      final calls = c['calls'] as List;
      for (var i = 0; i < calls.length; i++) {
        final call = calls[i] as List;
        final method = call[0] as String;
        final args = call[1] as List;
        final kw = (call[2] as Map).cast<String, Object?>();
        final got = switch (method) {
          'on_shockable' => _onShockable(dl, args, kw),
          'on_rhythm' => _onRhythm(dl, args, kw),
          'on_rate' => _onRate(dl, args, kw),
          'on_beat_check' => _onBeatCheck(dl, args, kw),
          'flush' => _flush(dl, args, kw),
          _ => null,
        };
        final r = got == null ? <List<Object?>>[] : _alertRows(got);
        rows.add(r);
        if (got == null) continue;
        ported++;
        for (final row in r) {
          final k = row[1] as String;
          kinds[k] = (kinds[k] ?? 0) + 1;
        }
        if (!_sameRows(r, call[3] as List)) {
          differing++;
          bad.add('call $i ($method): $r, expected ${call[3]}');
        }
      }
      final counts = {...dl.beatCheckCounts, 'waiting': dl.waitingWindows};
      for (final e in dl.beatCheckCounts.entries) {
        beatCheck[e.key] = (beatCheck[e.key] ?? 0) + e.value;
      }
      expect(
        bad,
        isEmpty,
        reason: '${bad.length} calls differ; the first: ${bad.take(3)}',
      );
      // munji-ai's report at the end of the case: the counts of the parts
      // ported, which no later part changes
      final report = c['report'] as Map<String, dynamic>;
      expect(counts, report['beat_check'], reason: 'beat_check');
      expect(dl.rhythmWindows, report['rhythm_windows'], reason: 'rhythm');
      expect(dl.afWindows, report['af_windows'], reason: 'af_windows');
      expect(dl.otherWindows, report['other_windows'], reason: 'other');
      expect(dl.noDataWindows, report['no_data_windows'], reason: 'no_data');
      expect(dl.leadOffWindows, report['lead_off_windows'], reason: 'lead');
      expect(
        dl.poorSignalWindows,
        report['poor_signal_windows'],
        reason: 'poor_signal_windows',
      );
      expect(
        dl.rateReportWindows,
        report['rate_report_windows'],
        reason: 'rate_report_windows',
      );
    });
  }

  test('totals', () {
    var calls = 0;
    final want = <String, int>{};
    final wantBeatCheck = <String, int>{};
    for (final c in cases) {
      for (final call in (c['calls'] as List).cast<List>()) {
        if (!_ported.contains(call[0])) continue;
        calls++;
        for (final row in (call[3] as List).cast<List>()) {
          final k = row[1] as String;
          want[k] = (want[k] ?? 0) + 1;
        }
      }
      final bc = (c['report'] as Map)['beat_check'] as Map;
      for (final e in bc.entries) {
        if (e.key == 'waiting') continue;
        wantBeatCheck[e.key as String] =
            (wantBeatCheck[e.key] ?? 0) + (e.value as int);
      }
    }
    final alerts = kinds.values.fold<int>(0, (s, n) => s + n);
    // ignore: avoid_print
    print(
      '${_ported.join(', ')}: $ported calls in ${port.length} cases '
      '(the golden file: $calls in ${cases.length}); $alerts alerts $kinds '
      '(the golden file: $want); $differing calls differ; beat check over '
      'the cases $beatCheck (the golden file: $wantBeatCheck)',
    );
    expect(ported, calls, reason: 'calls run');
    expect(kinds, want, reason: 'alerts by kind');
    expect(differing, 0, reason: 'calls that differ');
    expect(beatCheck, wantBeatCheck, reason: 'beat check over the cases');
  });
}

/// The decision layer's inputs ported so far.
const _ported = {
  'on_shockable',
  'on_rhythm',
  'on_rate',
  'on_beat_check',
  'flush',
};

/// export/app_golden_v2.py _de, for on_shockable: [t, p_shockable, rate] and
/// usable, lead_off, beats, p_vt, no_data; p_shockable null is NaN. Of the
/// rate report on_shockable reads only its bpm (null is NaN, as _de's _num).
/// beats is the own-beat check's input, off in munji-ai's config and not
/// ported: with it off, munji-ai's alerts do not depend on it.
List<Alert> _onShockable(DecisionLayer dl, List args, Map<String, Object?> kw) {
  _onlyKnown(kw, const {
    'rate',
    'usable',
    'lead_off',
    'beats',
    'p_vt',
    'no_data',
  });
  expect(args.length, inInclusiveRange(2, 3), reason: 'on_shockable args');
  final rate = (args.length > 2 ? args[2] : kw['rate']) as Map?;
  final noData = kw['no_data'] as String?;
  return dl.onShockable(
    _num(args[0]),
    _num(args[1]),
    rateBpm: rate == null ? null : _num(rate['bpm']),
    usable: kw['usable'] as bool? ?? true,
    leadOff: kw['lead_off'] as bool?,
    pVt: (kw['p_vt'] as num?)?.toDouble(),
    noData: noData == null ? null : GapCause.values.byName(noData),
  );
}

/// export/app_golden_v2.py _de, for on_rhythm: [t, [p_nsr, p_af, p_other]]
/// and usable, lead_off; a probability null is NaN.
List<Alert> _onRhythm(DecisionLayer dl, List args, Map<String, Object?> kw) {
  _onlyKnown(kw, const {'usable', 'lead_off'});
  expect(args.length, 2, reason: 'on_rhythm args');
  final p = args[1] as List;
  expect(p.length, 3, reason: 'on_rhythm probs');
  return dl.onRhythm(
    _num(args[0]),
    (_num(p[0]), _num(p[1]), _num(p[2])),
    usable: kw['usable'] as bool? ?? true,
    leadOff: kw['lead_off'] as bool?,
  );
}

/// export/app_golden_v2.py _de, for on_rate: [t, rate] and usable, lead_off,
/// complete. rate: null (the window had a sample missing) or {bpm, findings:
/// [kind, severity, value, detail], withheld}; a value null is NaN. withheld
/// (the gap search's, for the report) is part 8-4 and not read.
List<Alert> _onRate(DecisionLayer dl, List args, Map<String, Object?> kw) {
  _onlyKnown(kw, const {'usable', 'lead_off', 'complete'});
  expect(args.length, 2, reason: 'on_rate args');
  final r = args[1] as Map?;
  final rate = r == null
      ? null
      : RateReport(
          bpm: _num(r['bpm']),
          findings: [
            for (final f in (r['findings'] as List).cast<List>())
              Finding(
                f[0] as String,
                f[1] as String,
                _num(f[2]),
                f[3] as String,
              ),
          ],
        );
  return dl.onRate(
    _num(args[0]),
    rate,
    usable: kw['usable'] as bool? ?? true,
    leadOff: kw['lead_off'] as bool?,
    complete: kw['complete'] as bool? ?? true,
  );
}

/// export/app_golden_v2.py _de, for on_beat_check: [{t, beats, spans,
/// final}].
List<Alert> _onBeatCheck(DecisionLayer dl, List args, Map<String, Object?> kw) {
  _onlyKnown(kw, const {});
  expect(args.length, 1, reason: 'on_beat_check args');
  final u = args[0] as Map;
  return dl.onBeatCheck(
    BeatUpdate(
      _num(u['t']),
      [for (final b in u['beats'] as List) b as int],
      [
        for (final s in (u['spans'] as List).cast<List>())
          (s[0] as int, s[1] as int),
      ],
      u['final'] as int,
    ),
  );
}

/// flush: no arguments.
List<Alert> _flush(DecisionLayer dl, List args, Map<String, Object?> kw) {
  _onlyKnown(kw, const {});
  expect(args, isEmpty, reason: 'flush args');
  return dl.flush();
}

/// A call with an argument this port does not read is a golden file it was
/// not written for.
void _onlyKnown(Map<String, Object?> kw, Set<String> known) {
  expect(kw.keys.toSet().difference(known), isEmpty, reason: 'kwargs');
}

/// export/app_golden_v2.py _num: null is NaN.
double _num(Object? v) => v == null ? double.nan : (v as num).toDouble();

/// export/app_golden_v2.py alert_rows: [t, kind, severity, source, at,
/// caregiver, advice, audience, cause], at null for the decision layer's
/// own alerts.
List<List<Object?>> _alertRows(List<Alert> alerts) => [
  for (final a in alerts)
    [
      a.t,
      a.kind,
      a.severity,
      a.source,
      null,
      a.evidence['caregiver'],
      a.evidence['advice'],
      a.evidence['audience'],
      a.evidence['cause'],
    ],
];

/// The rows as the checker compares them (_rows_no_at): at left out, t
/// within 1e-6 s, every other field exactly.
bool _sameRows(List<List<Object?>> got, List want) {
  if (got.length != want.length) return false;
  for (var i = 0; i < got.length; i++) {
    final g = got[i], w = want[i] as List;
    if (g.length != 9 || w.length != 9) return false;
    if (((g[0] as num) - (w[0] as num)).abs() > 1e-6) return false;
    for (var k = 1; k < 9; k++) {
      if (k != 4 && g[k] != w[k]) return false;
    }
  }
  return true;
}
