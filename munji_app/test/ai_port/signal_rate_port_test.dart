import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/ai/ai_signal.dart';
import 'package:munji_app/ai/beat_segmenter.dart';
import 'package:munji_app/ai/p_wave.dart';
import 'package:munji_app/ai/quality_gate.dart';
import 'package:munji_app/ai/rate_rules.dart';

import 'golden_v2_feed.dart';

/// The rate engine and BeatTrack in AiSignal (lib/ai/ai_signal.dart:
/// pWave, beatChecks, rateRows), against munji-ai's app reference
/// (munji_ai/inference/app_reference.py _tick, _beat_window,
/// _beat_window_no_data, _rate, _rate_no_data, _resume, finish; munji_ai
/// 0a368cb), on the cases of exports/app_reference_golden_v2.json and their
/// on_beat_check calls in exports/decision_golden_v2.json; both read where
/// they are, never copied here:
///
///   flutter test test/ai_port/signal_rate_port_test.dart
///
/// MUNJI_GOLDEN_V2  the app golden, version 2 (default: munji-ai beside this
///                  repository's folder)
/// MUNJI_DL_GOLDEN  the decision layer's golden (default: the same folder)
/// MUNJI_RE_GOLDEN  the rate engine's golden, for the P wave stored for
///                  synthetic/clean (D; default: the same folder)
///
/// Models: the app's gate and beat model (QualityGate.fromAsset,
/// BeatSegmenter.fromAsset), as the rows' usable, mean and centres come
/// from them; standInModels' ShockableNet, RhythmNet, namer and wide (the
/// wide baseline, which patch-on runs since 7-4), which no field checked
/// here reads. Each case's events go to AiSignal through
/// golden_v2_feed.dart's feedEvents, then finish().
///
/// A. beatChecks against the case's on_beat_check calls (args[0]): t, beats,
///    spans and final, exactly.
/// B. rateRows against the case's expected.rate, one for one: t, usable,
///    lead_off, findings (kinds, in order; [] with no report), beats
///    (report.nBeats; 0 with no report) and no_data exactly; mean within
///    1e-4 (the golden's p tolerance), null equal to null.
/// C. p_wave (7-4, patch-on sets pWave): each rate row's the golden's, one
///    for one. (Until 7-4 it was counted, not compared: false here.)
/// D. gap/restart with standInModels and pWave set before the first event to
///    the P wave stored for synthetic/clean (PWave.fromJson): every rate row
///    ending at or before the second measurement's first sample (its tick
///    ran before the samples came back) has pWave true; every row after it
///    false until the tick where the second measurement's patch-on finds
///    its template, and from that tick as that record's p_wave; pWave at
///    the end as that record. (Until 7-4: every row after it false, and
///    pWave null at the end.)
///
/// Expected (18 December 2026, written before the first run; the task
/// file's, 7-6c):
///   A. 778 of 778 updates the same: 752 windows and 26 flushes, 678
///      analysed spans and 9,053 beats (as 7-6b, now through AiSignal and
///      the real beat model).
///   B. 2,728 of 2,728 rows the same. Per case 105, except synthetic/af 209,
///      synthetic/asystole 65, synthetic/brady and synthetic/profound 113
///      each, synthetic/svt and synthetic/svt_jitter 116 each, synthetic/pvc
///      129, synthetic/noise 89, synthetic/lead_off 81, synthetic/wct 89 and
///      synthetic/small 33. In all: 222 with no_data (patch 85, bluetooth
///      98, intended 39) and 2,505 usable; lead_off false 2,667, true 32 and
///      null 29; 129,423 beats; findings: tachycardia 281,
///      extreme_tachycardia 239, pause 6, asystole 117, bradycardia 153,
///      extreme_bradycardia 220, sustained_bradycardia 48,
///      profound_bradycardia 52.
///   C. The golden says p_wave true in 2,125 rows; here pWave is false in
///      every row. They differ only in that flag, not in any finding or beat
///      count (B).
///   D. As described, with no exception.
///   E. No regression. flutter test test/ai_port on main (5004324) before
///      this change: 127 passed, 1 skipped. After: the same, plus this test;
///      golden_v2_suite.dart's tests (app_golden_v2_port_test.dart) pass
///      unchanged; beat_track_port_test.dart and rate_engine_port_test.dart
///      pass; flutter analyze: no new issue (main has 1, valid_regexps in
///      lib/services/input_rules.dart).
///
/// Result (18 December 2026, munji-app 5004324 plus this change, munji_ai
/// 0a368cb; the first run, nothing changed after it):
///   A. 778 of 778 the same (752 windows, 26 flushes); 678 analysed spans,
///      9,053 beats. As expected.
///   B. 2,728 of 2,728 the same; the rows per case as listed; no_data 222
///      (patch 85, bluetooth 98, intended 39), 2,505 usable; lead_off false
///      2,667, true 32, null 29; 129,423 beats; the findings as listed. As
///      expected.
///   C. The golden 2,125 rows p_wave true, here 0. As expected.
///   D. Measurements [0, 36248]: 42 of 42 rows before pWave true, 63 of 63
///      after false, pWave null at the end. As expected.
///   E. flutter test test/ai_port: 132 passed, 1 skipped (127 and 1 before,
///      plus this file's 5); app_golden_v2_port_test.dart 53 of 53,
///      unchanged; beat_track_port_test.dart 6 of 6;
///      rate_engine_port_test.dart 6 of 6; flutter analyze: the same 1 issue
///      as main. As expected.
///   Time per case (events, every stage with the app's gate and beat model,
///   finish; a computer, debug test run): 142 ms (synthetic/small, 33 rate
///   rows) to 734 ms (synthetic/af, 209), 9.1 s for the 26.
///   Planted changes, undone after: the beat check's centres the N beats
///   only, the rate row's usable at the morphology line, a new measurement
///   not clearing pWave: A 717 of 778, B 2,567 of 2,728, D 0 of 63 false.
///
/// Expected (18 December 2026, written before the first run; the task
/// file's, 7-4: patch-on in AiSignal, C and D as above):
///   A and B as before: 778 of 778, 2,728 of 2,728 (the P wave changes no
///   finding and no beat count in these cases).
///   C. p_wave the golden's in 2,728 of 2,728 rows, true in 2,125.
///   D. Measurements [0, 36248]; the rows before it all true; the rows
///      after it false until the second patch-on (the golden: t 185.0,
///      p_wave true), true from it; pWave set at the end.
///
/// Result (18 December 2026, munji-app 859a2ec plus 7-4, munji_ai 068b3a6;
/// the first run, nothing changed after it):
///   A. 778 of 778. B. 2,728 of 2,728.
///   C. 2,728 of 2,728 rows the same; true in 2,125, here and in the golden.
///   D. Measurements [0, 36248]: 42 of 42 rows before it true; after it 16
///      of 16 false up to the second patch-on (t 185.0, p_wave true), 47 of
///      47 true from it; pWave set at the end. As expected.
///   Time, this file alone on a Windows computer (debug test run): 35.4 s
///   for the 26 cases; main on the same computer 34.0 s.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized(); // rootBundle, for the models
  final env = Platform.environment;
  final v2File = File(
    env['MUNJI_GOLDEN_V2'] ??
        '../../../munji-ai/exports/app_reference_golden_v2.json',
  );
  final dlFile = File(
    env['MUNJI_DL_GOLDEN'] ??
        '../../../munji-ai/exports/decision_golden_v2.json',
  );
  final reFile = File(
    env['MUNJI_RE_GOLDEN'] ??
        '../../../munji-ai/exports/rate_engine_golden.json',
  );

  final missing = [
    for (final f in [v2File, dlFile, reFile])
      if (!f.existsSync()) f.path,
  ];
  if (missing.isNotEmpty) {
    test(
      'the rate engine and BeatTrack in AiSignal',
      () {},
      skip:
          'no golden file at ${missing.join(', ')} (set MUNJI_GOLDEN_V2, '
          'MUNJI_DL_GOLDEN, MUNJI_RE_GOLDEN)',
    );
    return;
  }

  final v2 = jsonDecode(v2File.readAsStringSync()) as Map<String, dynamic>;
  final dl = jsonDecode(dlFile.readAsStringSync()) as Map<String, dynamic>;
  final cases = (v2['cases'] as List).cast<Map<String, dynamic>>();
  final dlCases = {
    for (final c in (dl['cases'] as List).cast<Map<String, dynamic>>())
      c['name'] as String: c,
  };

  late QualityGate gate;
  late BeatSegmenter beat;
  final runs = <String, CaseRun>{};

  setUpAll(() async {
    gate = await QualityGate.fromAsset();
    beat = await BeatSegmenter.fromAsset();
    final AiModels models = (
      gate: gate.run,
      beat: beat.run,
      shockable: standInModels.shockable,
      rhythm: standInModels.rhythm,
      pVt: standInModels.pVt,
      wide: standInModels.wide,
      comparator: standInModels.comparator,
    );
    for (final c in cases) {
      final name = c['name'] as String;
      final input = c['input'] as Map<String, dynamic>;
      final events = goldenEventList(
        base64.decode(input['packets_b64'] as String),
        input['arrivals'] as List,
        input['events'] as List,
      );
      final sig = AiSignal(models);
      final clock = Stopwatch()..start();
      feedEvents(sig, events);
      sig.finish();
      clock.stop();
      runs[name] = CaseRun(
        name,
        sig,
        ((c['expected'] as Map<String, dynamic>)['rate'] as List)
            .cast<Map<String, dynamic>>(),
        [
          for (final call in (dlCases[name]!['calls'] as List).cast<List>())
            if (call[0] == 'on_beat_check')
              (call[1] as List)[0] as Map<String, dynamic>,
        ],
        clock.elapsedMicroseconds / 1000.0,
      );
    }
  });

  tearDownAll(() {
    gate.close();
    beat.close();
  });

  test('time per case', () {
    var total = 0.0;
    for (final r in runs.values) {
      say(
        '  ${r.name}: ${r.ms.toStringAsFixed(0)} ms, ${r.sig.rateRows.length} '
        'rate rows, ${r.sig.beatChecks.length} beat checks',
      );
      total += r.ms;
    }
    say(
      'time: ${(total / 1000).toStringAsFixed(1)} s for ${runs.length} '
      'cases (events, every stage and the models, finish)',
    );
    expect(runs.length, 26);
  });

  test('A. beat checks: every update, in order', () {
    var total = 0, same = 0, windows = 0, flushes = 0, spans = 0, beats = 0;
    String? first;
    for (final r in runs.values) {
      final got = r.sig.beatChecks;
      for (var i = 0; i < got.length || i < r.want.length; i++) {
        total++;
        final u = i < got.length ? got[i] : null;
        final w = i < r.want.length ? r.want[i] : null;
        if (u != null) {
          if (i == got.length - 1) {
            flushes++;
          } else {
            windows++;
          }
          spans += u.spans.length;
          beats += u.beats.length;
        }
        if (u != null && w != null && sameUpdate(u, w)) {
          same++;
        } else {
          first ??=
              '${r.name} t ${u?.t ?? w?['t']}: golden $w, port '
              '${u == null ? null : plain(u)}';
        }
      }
    }
    say(
      'A. beat checks: $same of $total the same ($windows windows, $flushes '
      'flushes); $spans analysed spans, $beats beats',
    );
    if (first != null) say('   first that differs: $first');
    expect(total, 778);
    expect(same, 778);
    expect(windows, 752);
    expect(flushes, 26);
    expect(spans, 678);
    expect(beats, 9053);
  });

  test('B. rate rows: every row, field by field', () {
    var total = 0, same = 0;
    String? first;
    final perCase = <String, int>{};
    final noData = <String, int>{};
    final lead = <String, int>{};
    final findings = <String, int>{};
    var usable = 0, beats = 0;
    for (final r in runs.values) {
      final got = r.sig.rateRows;
      perCase[r.name] = got.length;
      for (final row in got) {
        final cause = row.noData?.name;
        if (cause != null) noData[cause] = (noData[cause] ?? 0) + 1;
        if (row.usable) usable++;
        lead['${row.leadOff}'] = (lead['${row.leadOff}'] ?? 0) + 1;
        beats += row.report?.nBeats ?? 0;
        for (final f in row.report?.findings ?? const <Finding>[]) {
          findings[f.kind] = (findings[f.kind] ?? 0) + 1;
        }
      }
      for (var i = 0; i < got.length || i < r.rate.length; i++) {
        total++;
        final u = i < got.length ? got[i] : null;
        final w = i < r.rate.length ? r.rate[i] : null;
        final field = u == null || w == null ? 'row' : rateDiff(u, w);
        if (field == null) {
          same++;
        } else {
          first ??=
              '${r.name} t ${u?.t ?? w?['t']}, $field: golden '
              '${w == null ? null : goldenField(w, field)}, port '
              '${u == null ? null : portField(u, field)}';
        }
      }
    }
    say('B. rate rows: $same of $total the same');
    if (first != null) say('   first that differs: $first');
    say(
      '   in all: no_data $noData (${noData.values.fold(0, (a, b) => a + b)}), '
      'usable $usable; lead_off $lead; $beats beats; findings $findings',
    );
    const other = {
      'synthetic/af': 209,
      'synthetic/asystole': 65,
      'synthetic/brady': 113,
      'synthetic/profound': 113,
      'synthetic/svt': 116,
      'synthetic/svt_jitter': 116,
      'synthetic/pvc': 129,
      'synthetic/noise': 89,
      'synthetic/lead_off': 81,
      'synthetic/wct': 89,
      'synthetic/small': 33,
    };
    final wrongCount = [
      for (final MapEntry(:key, :value) in perCase.entries)
        if (value != (other[key] ?? 105)) '$key $value',
    ];
    if (wrongCount.isNotEmpty) {
      say('   rows per case not as expected: $wrongCount');
    }
    expect(total, 2728);
    expect(same, 2728);
    expect(wrongCount, isEmpty);
    expect(noData, {'patch': 85, 'bluetooth': 98, 'intended': 39});
    expect(usable, 2505);
    expect(lead, {'false': 2667, 'true': 32, 'null': 29});
    expect(beats, 129423);
    expect(findings, {
      'tachycardia': 281,
      'extreme_tachycardia': 239,
      'pause': 6,
      'asystole': 117,
      'bradycardia': 153,
      'extreme_bradycardia': 220,
      'sustained_bradycardia': 48,
      'profound_bradycardia': 52,
    });
  });

  test('C. p_wave: each row the golden\'s', () {
    var total = 0, same = 0, golden = 0, port = 0;
    final first = <String>[];
    for (final r in runs.values) {
      expect(r.sig.rateRows.length, r.rate.length, reason: r.name);
      for (var i = 0; i < r.rate.length; i++) {
        final want = r.rate[i]['p_wave'] as bool;
        final got = r.sig.rateRows[i].pWave;
        total++;
        if (want) golden++;
        if (got) port++;
        if (got == want) {
          same++;
        } else if (first.length < 5) {
          first.add('${r.name} at ${r.rate[i]['t']}: $got, expected $want');
        }
      }
    }
    say(
      'C. p_wave: $same of $total rows the same; true: the golden $golden, '
      'here $port${first.isEmpty ? '' : '; first: ${first.join('; ')}'}',
    );
    expect(same, total);
    expect(total, 2728);
    expect(golden, 2125);
  });

  test('D. a new measurement clears the P wave until its own patch-on', () {
    final stored =
        (jsonDecode(reFile.readAsStringSync())['cases'] as List)
                .cast<Map<String, dynamic>>()
                .firstWhere((c) => c['name'] == 'synthetic/clean')['p_wave']
            as Map<String, dynamic>;
    final c = cases.firstWhere((c) => c['name'] == 'gap/restart');
    final input = c['input'] as Map<String, dynamic>;
    final sig = AiSignal(standInModels)..pWave = PWave.fromJson(stored);
    feedEvents(
      sig,
      goldenEventList(
        base64.decode(input['packets_b64'] as String),
        input['arrivals'] as List,
        input['events'] as List,
      ),
    );
    sig.finish();
    final m = sig.timeline.measurements;
    final second = m.length > 1 ? m[1] : null;
    final before = [
      for (final row in sig.rateRows)
        if (second != null && row.end <= second) row,
    ];
    // the second measurement's patch-on: its tick and its p_wave
    final rec = sig.patchOn;
    final found = rec.t;
    final cleared = [
      for (final row in sig.rateRows)
        if ((second == null || row.end > second) &&
            (found == null || row.t < found))
          row,
    ];
    final after = [
      for (final row in sig.rateRows)
        if ((second == null || row.end > second) &&
            found != null &&
            row.t >= found)
          row,
    ];
    final beforeTrue = before.where((row) => row.pWave).length;
    final clearedFalse = cleared.where((row) => !row.pWave).length;
    final afterAsIt = after.where((row) => row.pWave == rec.pWave).length;
    say(
      'D. new measurement: measurements $m; before it $beforeTrue of '
      '${before.length} rows pWave true; after it $clearedFalse of '
      '${cleared.length} false up to the second patch-on (t $found, p_wave '
      '${rec.pWave}), $afterAsIt of ${after.length} as it from there; pWave '
      'at the end ${sig.pWave == null ? 'null' : 'set'}',
    );
    expect(m.length, 2);
    expect(sig.patchOns.length, 1);
    expect(rec.measurement, 1);
    expect(before, isNotEmpty);
    expect(cleared, isNotEmpty);
    expect(after, isNotEmpty);
    expect(beforeTrue, before.length);
    expect(clearedFalse, cleared.length);
    expect(afterAsIt, after.length);
    expect(sig.pWave != null, rec.pWave);
  });
}

// ------------------------------------------------------------------ helpers

void say(String s) {
  // ignore: avoid_print
  print(s);
}

/// One case: AiSignal after finish(), the golden's rate rows, munji-ai's
/// on_beat_check arguments, and the time it took (ms).
class CaseRun {
  CaseRun(this.name, this.sig, this.rate, this.want, this.ms);

  final String name;
  final AiSignal sig;
  final List<Map<String, dynamic>> rate;
  final List<Map<String, dynamic>> want;
  final double ms;
}

/// The first field of a rate row that differs from the golden's, or null.
String? rateDiff(RateRow u, Map<String, dynamic> w) {
  for (final field in const [
    't',
    'usable',
    'lead_off',
    'findings',
    'beats',
    'no_data',
    'mean',
  ]) {
    final g = goldenField(w, field), p = portField(u, field);
    final ok = switch (field) {
      'findings' => listSame(g as List, p as List),
      'mean' =>
        g == null || p == null
            ? g == p
            : ((g as num).toDouble() - (p as double)).abs() <= 1e-4,
      't' => (g as num).toDouble() == p,
      _ => g == p,
    };
    if (!ok) return field;
  }
  return null;
}

Object? goldenField(Map<String, dynamic> w, String field) => switch (field) {
  'findings' => (w['findings'] as List).cast<String>(),
  _ => w[field],
};

Object? portField(RateRow u, String field) => switch (field) {
  't' => u.t,
  'usable' => u.usable,
  'lead_off' => u.leadOff,
  'findings' => [for (final f in u.report?.findings ?? const []) f.kind],
  'beats' => u.report?.nBeats ?? 0,
  'no_data' => u.noData?.name,
  'mean' => u.mean,
  _ => throw ArgumentError(field),
};

/// An update and munji-ai's on_beat_check argument: t, beats, spans and
/// final, exactly.
bool sameUpdate(BeatUpdate u, Map<String, dynamic> w) {
  final spans = (w['spans'] as List).cast<List>();
  if ((w['t'] as num).toDouble() != u.t) return false;
  if (w['final'] != u.finalBefore) return false;
  if (!listSame(u.beats, w['beats'] as List)) return false;
  if (spans.length != u.spans.length) return false;
  for (var i = 0; i < spans.length; i++) {
    if (spans[i][0] != u.spans[i].$1 || spans[i][1] != u.spans[i].$2) {
      return false;
    }
  }
  return true;
}

/// An update as munji-ai's argument reads.
Map<String, Object> plain(BeatUpdate u) => {
  't': u.t,
  'beats': u.beats,
  'spans': [
    for (final s in u.spans) [s.$1, s.$2],
  ],
  'final': u.finalBefore,
};

bool listSame(List a, List b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
