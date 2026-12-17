import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/ai/decision_layer.dart';
import 'package:munji_app/ai/packet_stream.dart';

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
/// Part 8-1: on_shockable and on_rhythm. Every other call gives [] here, so
/// the checker gives DIFFERS at the first one of them that returned an alert
/// in munji-ai. The calls of this part must give back munji-ai's rows: [t,
/// kind, severity, source, at, caregiver, advice, audience, cause] (at: null
/// for the decision layer's own; not compared, as the checker's _rows_no_at),
/// t within 1e-6 s and every other field exactly.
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
  // the calls of this part run, their alerts by kind, and those that differ
  var ported = 0, differing = 0;
  final kinds = <String, int>{};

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
      expect(
        bad,
        isEmpty,
        reason: '${bad.length} calls differ; the first: ${bad.take(3)}',
      );
    });
  }

  test('totals', () {
    var calls = 0;
    final want = <String, int>{};
    for (final c in cases) {
      for (final call in (c['calls'] as List).cast<List>()) {
        if (call[0] != 'on_shockable' && call[0] != 'on_rhythm') continue;
        calls++;
        for (final row in (call[3] as List).cast<List>()) {
          final k = row[1] as String;
          want[k] = (want[k] ?? 0) + 1;
        }
      }
    }
    final alerts = kinds.values.fold<int>(0, (s, n) => s + n);
    // ignore: avoid_print
    print(
      'on_shockable and on_rhythm: $ported calls in ${port.length} cases '
      '(the golden file: $calls in ${cases.length}); $alerts alerts $kinds '
      '(the golden file: $want); $differing calls differ',
    );
    expect(ported, calls, reason: 'calls run');
    expect(kinds, want, reason: 'alerts by kind');
    expect(differing, 0, reason: 'calls that differ');
  });
}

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
