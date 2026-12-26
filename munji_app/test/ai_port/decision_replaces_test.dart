import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/ai/decision_layer.dart';
import 'package:munji_app/ai/rate_rules.dart' show Finding, RateReport;

import 'decision_calls.dart';

/// An alert that escalates names the alert it replaces (task 9, E1 part B):
/// the port against munji-ai's exports/decision_replaces_golden.json (made by
/// munji_ai/export/decision_replaces_golden.py, munji_ai c16674a), and one
/// probe of a path that file never takes (P1, below).
///
///   flutter test test/ai_port/decision_replaces_test.dart
///
/// MUNJI_DL_REPLACES_GOLDEN  the golden file; read where it is, never copied
///                           here (default: munji-ai beside this
///                           repository's folder)
///
/// Each case is replayed on a new DecisionLayer built with the case's own
/// config (every DecisionConfig field; a key with no Dart field fails the
/// case). Every call must give back the golden's alerts, as many and in
/// order, each [t, kind, severity, source, detail, evidence] exactly: the
/// whole evidence, replaces included, with its keys in the same order (a NaN
/// here is the golden's null).
///
/// Expected (26 December 2026, written before the first run; from the
/// golden's alerts, munji_ai c16674a):
///   R1   pause 120.0; asystole 122.5 replaces {t: 120.0, kind: pause}.
///   R2   sustained_bradycardia 0.0; profound_bradycardia 5.0 replaces
///        {t: 0.0, kind: sustained_bradycardia}.
///   R3   asystole 0.0, no replaces.
///   R4   pause 0.0; asystole 17.5, no replaces (the episode ended).
///   R5   VF/VT 7.5; asystole 12.5, no replaces (the pause was held back).
///   R7a  beat_check_pause on: pause 100.0 (delay_s 1.0); asystole 102.5
///        (delay_s 0.0, from _asystoleNow) replaces {t: 100.0, kind: pause}.
///   R7b  beat_check_pause on: pause 100.0; asystole 117.5 (delay_s 0.0), no
///        replaces (the waiting windows may close the episode).
///   In all: 7 of 7 cases the same; 13 alerts, 3 of them with replaces.
///   R1 to R5 with the default config; R7a and R7b differ from it in
///   beat_check_pause only.
///
/// Result (26 December 2026, munji-app 24eab05 plus this change, munji_ai
/// c16674a; the first run, nothing changed after it): 8 of 8 passed, every
/// case as expected; 13 alerts, 3 with replaces (R1, R2, R7a). flutter test:
/// 711 passed, 2 skipped (703 and 2 on main, plus this file's 8); no other
/// test changed its result. flutter analyze: the same 1 issue as main.
///   Planted changes, each undone after: _absenceSentOpen without the
///   waiting windows: R7b fails. _rateSent not cleared when the episode
///   ends: no case fails. That record is read only on an escalation, which
///   needs the episode's level set; a level set while the alert was held
///   back (a shock alert open) after an earlier episode sent one would show
///   it, and this golden has no such case.
///
/// P1, the probe for that case: an old episode sent an alert and ended, a new
/// episode's first alert was held back (a shock alert open), then it
/// escalates to asystole. On a new DecisionLayer with the default config:
/// on_rate at 0.0 with a pause, then six rate windows with no finding at 2.5
/// to 15.0 (the absence episode ends); then for i = 0 to 5, t = 17.5 + 2.5 i:
/// on_shockable(t, 0.9, bpm NaN), and on_rate(t) with no finding for i < 4, a
/// pause at 27.5 (held back: VF/VT open) and an asystole at 30.0. Rate
/// windows with leads on; findings pause (warning, 4.0) and asystole
/// (critical, 7.0), as the golden's.
///
/// Expected (26 December 2026, written before the first run of P1): munji_ai's
/// decision_layer.py (main, c16674a) on the same calls, by a script outside
/// munji_ai that writes nothing there. Its alerts, every field:
///   on_rate 0.0       pause 0.0, warning, rate, "", {value: 4.0, notify:
///                     urgent, caregiver: ask_patient_first, advice:
///                     symptoms}
///   on_shockable 25.0 VF/VT 25.0, critical, shockable, "life-threatening
///                     ventricular rhythm: ventricular fibrillation or
///                     tachycardia", {p_shockable: 0.9, bpm: null,
///                     shadow_name: VF/VT, p_vt: [null, null, null, null],
///                     beats_guess: VF/VT, save_ecg: {start: -5.0, end:
///                     55.0}, caregiver: now, advice: symptoms}
///   on_rate 30.0      asystole 30.0, critical, rate, "", {value: 7.0,
///                     notify: emergent, save_ecg: {start: 0.0, end: 60.0},
///                     caregiver: now, advice: symptoms}: no replaces (the
///                     record of the episode that ended was cleared).
///   No other call gives an alert. With _rateSent not cleared (planted,
///   undone after): P1 fails, the asystole naming the pause at 0.0.
/// Result (26 December 2026; the first run of P1, nothing changed after it):
/// P1 as expected, every field; with the clear planted out, P1 fails, its
/// asystole with replaces {t: 0.0, kind: pause}. This file: 9 of 9 (7 cases,
/// the summary, P1). flutter test: 712 passed, 2 skipped (main's 703 and 2,
/// plus these 9). flutter analyze: the same 1 issue as main.
void main() {
  _probeStaleRecord();

  final env = Platform.environment;
  final goldenFile = File(
    env['MUNJI_DL_REPLACES_GOLDEN'] ??
        '../../../munji-ai/exports/decision_replaces_golden.json',
  );
  if (!goldenFile.existsSync()) {
    test(
      'decision layer replaces golden',
      () {},
      skip:
          'no golden file at ${goldenFile.path} (set MUNJI_DL_REPLACES_GOLDEN)',
    );
    return;
  }

  final golden =
      jsonDecode(goldenFile.readAsStringSync()) as Map<String, dynamic>;
  final cases = (golden['cases'] as List).cast<Map<String, dynamic>>();

  // case name -> its alerts, as [t, kind, replaces or null]
  final got = <String, List<(double, String, Object?)>>{};
  // case name -> the config fields that differ from the default
  final differs = <String, List<String>>{};

  for (final c in cases) {
    final name = c['name'] as String;

    test(name, () {
      final cfg = (c['config'] as Map).cast<String, Object?>();
      differs[name] = _differsFromDefault(cfg);
      final dl = DecisionLayer(_config(cfg));
      final mine = <(double, String, Object?)>[];
      final calls = c['calls'] as List;
      for (var i = 0; i < calls.length; i++) {
        final call = calls[i] as List;
        final method = call[0] as String;
        final args = call[1] as List;
        final kw = (call[2] as Map).cast<String, Object?>();
        final want = (call[3] as List).cast<Map<String, dynamic>>();
        final alerts = switch (method) {
          'on_shockable' => onShockableCall(dl, args, kw),
          'on_rate' => onRateCall(dl, args, kw),
          'on_beat_check' => onBeatCheckCall(dl, args, kw),
          _ => fail('$name call $i: $method is not replayed here'),
        };
        final rows = [for (final a in alerts) _row(a)];
        final wantRows = [
          for (final w in want)
            {
              't': w['t'],
              'kind': w['kind'],
              'severity': w['severity'],
              'source': w['source'],
              'detail': w['detail'],
              'evidence': w['evidence'],
            },
        ];
        expect(
          _same(rows, wantRows),
          isTrue,
          reason:
              '$name call $i ($method):\n  got  ${jsonEncode(rows)}\n'
              '  want ${jsonEncode(wantRows)}',
        );
        for (final a in alerts) {
          mine.add((a.t, a.kind, a.evidence['replaces']));
        }
      }
      got[name] = mine;
    });
  }

  test('expected (written before the first run)', () {
    final expected = <String, List<(double, String, Object?)>>{
      'R1': [
        (120.0, 'pause', null),
        (122.5, 'asystole', {'t': 120.0, 'kind': 'pause'}),
      ],
      'R2': [
        (0.0, 'sustained_bradycardia', null),
        (
          5.0,
          'profound_bradycardia',
          {'t': 0.0, 'kind': 'sustained_bradycardia'},
        ),
      ],
      'R3': [(0.0, 'asystole', null)],
      'R4': [(0.0, 'pause', null), (17.5, 'asystole', null)],
      'R5': [(7.5, 'VF/VT', null), (12.5, 'asystole', null)],
      'R7a': [
        (100.0, 'pause', null),
        (102.5, 'asystole', {'t': 100.0, 'kind': 'pause'}),
      ],
      'R7b': [(100.0, 'pause', null), (117.5, 'asystole', null)],
    };
    // ignore: avoid_print
    print('cases replayed: ${got.length} of ${cases.length}');
    for (final MapEntry(key: name, value: alerts) in got.entries) {
      // ignore: avoid_print
      print(
        '  $name: ${[for (final (t, k, r) in alerts) '$k $t${r == null ? '' : ' replaces ${jsonEncode(r)}'}'].join('; ')}'
        '${differs[name]!.isEmpty ? '' : '  (config: ${differs[name]!.join(', ')})'}',
      );
    }
    expect(got.keys.toList(), expected.keys.toList());
    for (final name in expected.keys) {
      expect(_same(got[name], expected[name]), isTrue, reason: name);
    }
    final all = [for (final a in got.values) ...a];
    expect(all.length, 13);
    expect(all.where((a) => a.$3 != null).length, 3);
    for (final name in ['R1', 'R2', 'R3', 'R4', 'R5']) {
      expect(differs[name], isEmpty, reason: '$name config');
    }
    for (final name in ['R7a', 'R7b']) {
      expect(differs[name], ['beat_check_pause'], reason: '$name config');
    }
  });
}

/// P1 (the file's comment): an old episode's record is not named by a new
/// episode's escalation whose first alert was held back.
void _probeStaleRecord() {
  test('P1. an escalation after a held-back alert, in a new episode', () {
    RateReport rate([List<Finding> findings = const []]) =>
        RateReport(bpm: double.nan, findings: findings);
    final pause = rate([Finding('pause', 'warning', 4.0, '')]);
    final asy = rate([Finding('asystole', 'critical', 7.0, '')]);

    final dl = DecisionLayer();
    final got = <(String, double, Map<String, Object?>)>[];
    for (var i = 0; i < 7; i++) {
      final t = i * 2.5;
      for (final a in dl.onRate(t, i == 0 ? pause : rate(), leadOff: false)) {
        got.add(('on_rate', t, _row(a)));
      }
    }
    for (var i = 0; i < 6; i++) {
      final t = 17.5 + i * 2.5;
      for (final a in dl.onShockable(t, 0.9, rateBpm: double.nan)) {
        got.add(('on_shockable', t, _row(a)));
      }
      final r = i == 4 ? pause : (i == 5 ? asy : rate());
      for (final a in dl.onRate(t, r, leadOff: false)) {
        got.add(('on_rate', t, _row(a)));
      }
    }

    final want = <(String, double, Map<String, Object?>)>[
      (
        'on_rate',
        0.0,
        {
          't': 0.0,
          'kind': 'pause',
          'severity': 'warning',
          'source': 'rate',
          'detail': '',
          'evidence': {
            'value': 4.0,
            'notify': 'urgent',
            'caregiver': 'ask_patient_first',
            'advice': 'symptoms',
          },
        },
      ),
      (
        'on_shockable',
        25.0,
        {
          't': 25.0,
          'kind': 'VF/VT',
          'severity': 'critical',
          'source': 'shockable',
          'detail':
              'life-threatening ventricular rhythm: ventricular '
              'fibrillation or tachycardia',
          'evidence': {
            'p_shockable': 0.9,
            'bpm': null,
            'shadow_name': 'VF/VT',
            'p_vt': [null, null, null, null],
            'beats_guess': 'VF/VT',
            'save_ecg': {'start': -5.0, 'end': 55.0},
            'caregiver': 'now',
            'advice': 'symptoms',
          },
        },
      ),
      (
        'on_rate',
        30.0,
        {
          't': 30.0,
          'kind': 'asystole',
          'severity': 'critical',
          'source': 'rate',
          'detail': '',
          'evidence': {
            'value': 7.0,
            'notify': 'emergent',
            'save_ecg': {'start': 0.0, 'end': 60.0},
            'caregiver': 'now',
            'advice': 'symptoms',
          },
        },
      ),
    ];
    // ignore: avoid_print
    print(
      'P1: ${[for (final (m, t, a) in got) '$m $t: ${a['kind']} ${a['t']}'
            '${(a['evidence'] as Map).containsKey('replaces') ? ' replaces ${jsonEncode((a['evidence'] as Map)['replaces'])}' : ''}'].join('; ')}',
    );
    expect(
      _same(
        [
          for (final (m, t, a) in got) [m, t, a],
        ],
        [
          for (final (m, t, a) in want) [m, t, a],
        ],
      ),
      isTrue,
      reason:
          'got  ${jsonEncode([
            for (final (m, t, a) in got) [m, t, a],
          ])}\n'
          'want ${jsonEncode([
            for (final (m, t, a) in want) [m, t, a],
          ])}',
    );
  });
}

/// The golden's config keys: every Python DecisionConfig field.
const _configKeys = {
  'shock_threshold',
  'shock_rule',
  'shock_episode_end',
  'af_threshold',
  'af_rule',
  'af_episode_end',
  'af_realert_s',
  'lead_off_rule',
  'poor_signal_rule',
  'gate_shockable_on_quality',
  'ventricular_hold',
  'rate_episode_end',
  'vfvt_naming',
  'own_beat_check',
  'own_beat_keep_median',
  'vfvt_zone',
  'beat_check',
  'beat_check_tachy',
  'beat_check_pause',
  'beat_check_max_wait',
  'rate_vote',
};

/// The case's config as a DecisionConfig: every key, each one a field.
DecisionConfig _config(Map<String, Object?> c) {
  expect(
    c.keys.toSet().difference(_configKeys),
    isEmpty,
    reason: 'config keys with no DecisionConfig field',
  );
  expect(
    _configKeys.difference(c.keys.toSet()),
    isEmpty,
    reason: 'DecisionConfig fields the config does not give',
  );
  (int, int) ints(Object? v) {
    final l = v as List;
    return (l[0] as int, l[1] as int);
  }

  (double, double) doubles(Object? v) {
    final l = v as List;
    return ((l[0] as num).toDouble(), (l[1] as num).toDouble());
  }

  double d(String k) => (c[k] as num).toDouble();
  int i(String k) => c[k] as int;
  bool b(String k) => c[k] as bool;

  return DecisionConfig(
    shockThreshold: d('shock_threshold'),
    shockRule: ints(c['shock_rule']),
    shockEpisodeEnd: i('shock_episode_end'),
    afThreshold: d('af_threshold'),
    afRule: ints(c['af_rule']),
    afEpisodeEnd: i('af_episode_end'),
    afRealertS: d('af_realert_s'),
    leadOffRule: ints(c['lead_off_rule']),
    poorSignalRule: ints(c['poor_signal_rule']),
    gateShockableOnQuality: b('gate_shockable_on_quality'),
    ventricularHold: (c['ventricular_hold'] as List).cast<String>(),
    rateEpisodeEnd: i('rate_episode_end'),
    vfvtNaming: b('vfvt_naming'),
    ownBeatCheck: b('own_beat_check'),
    ownBeatKeepMedian: b('own_beat_keep_median'),
    vfvtZone: doubles(c['vfvt_zone']),
    beatCheck: b('beat_check'),
    beatCheckTachy: b('beat_check_tachy'),
    beatCheckPause: b('beat_check_pause'),
    beatCheckMaxWait: d('beat_check_max_wait'),
    rateVote: c['rate_vote'] == null ? null : ints(c['rate_vote']),
  );
}

/// The config keys whose value is not the Dart default's.
List<String> _differsFromDefault(Map<String, Object?> c) {
  const d = DecisionConfig();
  final dflt = <String, Object?>{
    'shock_threshold': d.shockThreshold,
    'shock_rule': [d.shockRule.$1, d.shockRule.$2],
    'shock_episode_end': d.shockEpisodeEnd,
    'af_threshold': d.afThreshold,
    'af_rule': [d.afRule.$1, d.afRule.$2],
    'af_episode_end': d.afEpisodeEnd,
    'af_realert_s': d.afRealertS,
    'lead_off_rule': [d.leadOffRule.$1, d.leadOffRule.$2],
    'poor_signal_rule': [d.poorSignalRule.$1, d.poorSignalRule.$2],
    'gate_shockable_on_quality': d.gateShockableOnQuality,
    'ventricular_hold': d.ventricularHold,
    'rate_episode_end': d.rateEpisodeEnd,
    'vfvt_naming': d.vfvtNaming,
    'own_beat_check': d.ownBeatCheck,
    'own_beat_keep_median': d.ownBeatKeepMedian,
    'vfvt_zone': [d.vfvtZone.$1, d.vfvtZone.$2],
    'beat_check': d.beatCheck,
    'beat_check_tachy': d.beatCheckTachy,
    'beat_check_pause': d.beatCheckPause,
    'beat_check_max_wait': d.beatCheckMaxWait,
    'rate_vote': d.rateVote == null ? null : [d.rateVote!.$1, d.rateVote!.$2],
  };
  return [
    for (final k in c.keys)
      if (!_same(c[k], dflt[k])) k,
  ];
}

/// An alert as the golden stores it, a NaN as null.
Map<String, Object?> _row(Alert a) => {
  't': a.t,
  'kind': a.kind,
  'severity': a.severity,
  'source': a.source,
  'detail': a.detail,
  'evidence': _plain(a.evidence),
};

/// [v] with every NaN as null, records as lists (the golden's JSON).
Object? _plain(Object? v) => switch (v) {
  final double x when x.isNaN => null,
  final Map m => {for (final e in m.entries) e.key: _plain(e.value)},
  final List l => [for (final x in l) _plain(x)],
  (final Object? a, final Object? b) => [_plain(a), _plain(b)],
  _ => v,
};

/// The same values, maps with their keys in the same order; records as
/// their fields.
bool _same(Object? a, Object? b) {
  if (a is (Object?, Object?, Object?) && b is (Object?, Object?, Object?)) {
    return _same([a.$1, a.$2, a.$3], [b.$1, b.$2, b.$3]);
  }
  if (a is List && b is List) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!_same(a[i], b[i])) return false;
    }
    return true;
  }
  if (a is Map && b is Map) {
    final ka = a.keys.toList(), kb = b.keys.toList();
    if (!_same(ka, kb)) return false;
    for (final k in ka) {
      if (!_same(a[k], b[k])) return false;
    }
    return true;
  }
  return a == b;
}
