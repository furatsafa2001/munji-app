import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/ai/decision_layer.dart';
import 'package:munji_app/ai/fast_narrow.dart';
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
/// Parts 8-1 to 8-4: on_shockable, on_rhythm, on_rate, on_beat_check, flush,
/// on_beats, on_template_beats, on_fast_narrow, on_patch_template and
/// set_baseline, every call the golden file holds (before 8-4, a call not
/// ported gave [] here, so the checker gave DIFFERS at the first of them that
/// returned an alert in munji-ai). The calls must give back munji-ai's rows: [t, kind,
/// severity, source, at, caregiver, advice, audience, cause] (at: null for
/// the decision layer's own; not compared, as the checker's _rows_no_at), t
/// within 1e-6 s and every other field exactly. At the end of each case, the
/// beat check's counts and the window counts must be those of munji-ai's
/// report for it.
///
/// Part 8-3 also checks:
/// B. The beat bookkeeping at the end of each case, against its stored
///    report (report() itself is part 8-4; the state is compared): beats
///    and pac_count (beatCounts), nsvt and nsvt_runs (nsvt), long_vt_runs
///    (longRuns), couplets and triplets (runs), bigeminy_episodes and
///    trigeminy_episodes (patterns), ectopy_examples (all five fields),
///    pvc_burden.daily for each day of 200 beats or more (beats, pvc; not
///    the tiers) and pvc_burden.peak_hour (t, burden, beats), and
///    analysis_hours.beats (beatWindowsAnalysed and the rest, each x 10 /
///    3600 h, within 1e-9). Every other value exactly.
/// C. Six probes of what the golden never sends (a WCT from the beat
///    model's beats, a couplet, a triplet, a trigeminy, a long run, an
///    hour's burden, a WCT by template), each on a new DecisionLayer with
///    the default config. Beat times: seq(parts), t from 0.0; for each part
///    (n, step, pattern), for k from 0 to n - 1, t = t + step, then a beat
///    at t with pattern[k % pattern.length]. Calls at t = 10.0 x j for j =
///    2, 3, ... while t <= the probe's end, each with the beats of t - 20.0
///    < time <= t (none when not usable). Rows exactly, t too.
///
/// Expected (18 December 2026, munji_ai 0a368cb, written before the first
/// run; the task file's, 8-3, from munji-ai's decision layer on Linux):
///   A. 8,467 calls ported, with 22 alerts among them; 0 differ. The
///      checker (--check-decision): 23 of 26 the same; the 3 that differ
///      stop first at a part still to come: synthetic/svt at call 180
///      (on_fast_narrow), synthetic/small and cinc/f450s at call 19
///      (on_patch_template). synthetic/wct is now the same, its template WCT
///      at call 162.
///   B. The same in 26 of 26 cases on every field listed. In all: N 8,493,
///      PAC 614, PVC 132; 1 NSVT; no couplet, triplet, long run or
///      trigeminy; 5 bigeminy episodes; 16 examples (PAC 8, PVC 5, bigeminy
///      2, NSVT 1); 25 days of 200 beats or more; no peak hour; 752 beat
///      windows.
///   C. 6 of 6 probes, every value of the task file's table, exactly:
///      P1 beats WCT, P2 ectopy, P3 unusable, P4 hour, P5 template WCT, P6
///      template not sized (each written out in its test below).
///   D. No regression. flutter test test/ai_port on main (4e1f80a) before
///      this change: 132 passed, 1 skipped. After: the same, plus the new
///      tests; the calls of 8-1 and 8-2 still give back their rows; flutter
///      analyze: no new issue (main has 1, valid_regexps in
///      lib/services/input_rules.dart).
///
/// Result (18 December 2026, munji-app 4e1f80a plus this change, munji_ai
/// 0a368cb; the first run, nothing changed after it):
///   A. 8,467 calls ported, 22 alerts among them (VF/VT 3, AF/AFL 3, pause
///      3, asystole 2, sustained_bradycardia 2, profound_bradycardia 3,
///      check_patch 5, WCT 1); 0 differ. --check-decision: 23 of 26 same;
///      synthetic/svt DIFFERS (first at call 180: on_fast_narrow),
///      synthetic/small and cinc/f450s DIFFERS (first at call 19:
///      on_patch_template); synthetic/wct same, its template WCT at call 162
///      (157.112 s). As expected.
///   B. 26 of 26 cases the same; N 8,493, PAC 614, PVC 132; 1 NSVT; no
///      couplet, triplet, long run or trigeminy; 5 bigeminy; 16 examples
///      (PAC 8, PVC 5, bigeminy 2, NSVT 1); 25 days of 200 beats; no peak
///      hour; 752 beat windows (678 analysed). As expected.
///   C. 6 of 6 probes the same. As expected.
///   D. flutter test test/ai_port: 140 passed, 1 skipped (132 and 1 before,
///      plus this file's 8 new tests); the calls of 8-1 and 8-2 give back
///      their rows (A); flutter analyze: the same 1 issue as main. As
///      expected.
///   Planted changes, each undone after: a pattern's first beat one cycle
///   short: B 24 of 26, C 4 of 6. Beats not deduped: B 0 of 26, C 2 of 6.
///   The template's rate line at 160 bpm: 1 call differs (synthetic/wct's
///   WCT), C 5 of 6.
///
/// Part 8-4 checks (printed as "8-4 A." to "8-4 D."; 8-3's B and C above
/// stay as they are):
/// A. Every call, as above; 8-3's A numbers are replaced by these.
/// B. report() at the end of each case equals the case's stored report,
///    every field and in its order, exactly (an int and a double of the same
///    value are equal); jsonEncode takes it.
/// C. After every call, takeRecordingRequests(): together, in order, they
///    are the report's recording_requests, each once. Every alert of a
///    RECORD_ON kind has save_ecg {start: t - 30.0, end: t + 30.0}.
/// D. Seven probes of paths the golden file never takes, each on a new
///    DecisionLayer with the default config. ev(kind, t): the info {bpm:
///    160.0, share: 1.0, vt_run: 0, regular_ms: 2.0, lorenz: -0.97,
///    organized: false, start_drop: 0.26, onset_drop: 0.53, rate_before:
///    75.0}, with any change given; calls usable, leads on, unless given.
///    Each alert as [t, kind, severity, source, detail, evidence], the whole
///    evidence, exactly; then the outcomes in fastNarrowLog, the report's
///    fast_narrow and recording_requests (an info there is the event's, null
///    for NaN); then vtActive, baselineWide, patchQrsMv and small_signal.
///
/// Expected, 8-4 (18 December 2026, munji_ai 0a368cb, written before the
/// first run; the task file's, from munji-ai's decision layer on Linux):
///   A. All 8,526 calls ported (on_fast_narrow 3, on_patch_template 28,
///      set_baseline 28 among them), with 25 alerts; 0 differ.
///      --check-decision 26 of 26 the same.
///   B. 26 of 26 the same. 26 recording requests in all: VF/VT 3, asystole
///      2, profound_bradycardia 3, WCT 1, fast_narrow 1, and 16 examples.
///      fast_narrow: 1 alert sent (synthetic/svt), 2 entries (synthetic/svt,
///      synthetic/svt_jitter, whose rate_before is null), none held, no WCT
///      by baseline. baseline_wide: true in 3 cases, false in 20, null in 3.
///      small_signal true in 2: synthetic/small (0.3605038174715412) and
///      cinc/f450s (0.2585393708466782). gap_search_withheld and vfvt_held
///      empty in all.
///   C. 26 of 26 cases. 10 alerts of a RECORD_ON kind, each with its
///      save_ecg.
///   D. 7 of 7 probes, every value of the task file's table, exactly: R1
///      held: signal, R2 held: WCT open, R3 held: shock window, R4 wide
///      baseline, R5 rate alert open, R6 template passed over, R7 small
///      templates (each written out in its test below).
///   E. No regression. flutter test test/ai_port on main (d19e1aa) before
///      this change: 140 passed, 1 skipped. After: the same, plus the new
///      tests; flutter analyze: no new issue (main has 1, valid_regexps in
///      lib/services/input_rules.dart).
///
/// Result, 8-4 (18 December 2026, munji-app d19e1aa plus this change,
/// munji_ai 0a368cb; the first run, nothing changed after it):
///   A. 8,526 calls ported (on_fast_narrow 3, on_patch_template 28,
///      set_baseline 28 among them), 25 alerts (VF/VT 3, AF/AFL 3, pause 3,
///      asystole 2, sustained_bradycardia 2, profound_bradycardia 3,
///      fast_narrow 1, check_patch 5, WCT 1, small_signal 2); 0 differ.
///      --check-decision: 26 of 26 same. As expected.
///   B. 26 of 26 the same. 26 recording requests: VF/VT 3, asystole 2,
///      profound_bradycardia 3, WCT 1, fast_narrow 1, examples 16.
///      fast_narrow: 1 alert (synthetic/svt at 170.0), 2 entries
///      (synthetic/svt at 170.0, synthetic/svt_jitter at 177.5), none held,
///      no WCT by baseline. baseline_wide true 3, false 20, null 3.
///      small_signal true in synthetic/small (0.3605038174715412) and
///      cinc/f450s (0.2585393708466782). gap_search_withheld and vfvt_held
///      empty in all. As expected.
///   C. 26 of 26 cases; 10 alerts of a RECORD_ON kind, 10 with their
///      save_ecg. As expected.
///   D. 7 of 7 probes the same. As expected.
///   E. flutter test test/ai_port: 149 passed, 1 skipped (140 and 1 before,
///      plus this file's 9 new tests); 8-3's B and C still 26 of 26 and 6
///      of 6; flutter analyze: the same 1 issue as main. As expected.
///   Planted changes, each undone after: _tachyTold always false: D 6 of 7
///   (R5). analysis_hours as count * 2.5 / 3600.0: B 25 of 26. No
///   recording request for an example: B 16 of 26, C 16 of 26.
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
  // the beat bookkeeping (B): cases the same, and totals over every case
  var bookSame = 0, analysedWindows = 0;
  final book = <String, int>{};
  final examples = <String, int>{};
  // 8-4: report() (B) and the recording requests (C) over every case
  var reportSame = 0, requestsSame = 0, recordOnAlerts = 0, saveEcgSame = 0;
  final requestReasons = <String, int>{};
  final fastNarrow = <String, Object>{};
  final baseline = <String, int>{};
  final small = <String, Object?>{};
  var withheldOrHeld = 0;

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
      final taken = <RecordingRequest>[];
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
          'on_beats' => _onBeats(dl, args, kw),
          'on_template_beats' => _onTemplateBeats(dl, args, kw),
          'on_fast_narrow' => _onFastNarrow(dl, args, kw),
          'on_patch_template' => _onPatchTemplate(dl, args, kw),
          'set_baseline' => _setBaseline(dl, args, kw),
          _ => null,
        };
        taken.addAll(dl.takeRecordingRequests());
        for (final a in got ?? const <Alert>[]) {
          if (!recordOn.contains(a.kind)) continue;
          recordOnAlerts++;
          if (_deepSame(a.evidence['save_ecg'], {
            'start': a.t - 30.0,
            'end': a.t + 30.0,
          })) {
            saveEcgSame++;
          }
        }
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
      final report = c['report'] as Map<String, dynamic>;
      // 8-4 B: report(), every field, in its order; jsonEncode takes it
      final mine = dl.report();
      final encodes = _encodes(mine);
      final reportDiff = [
        if (!_deepSame(mine.keys.toList(), report.keys.toList()))
          'keys: ${mine.keys.toList()}',
        for (final k in report.keys)
          if (!_deepSame(mine[k], report[k]))
            '$k: port ${mine[k]}, golden ${report[k]}',
        if (!encodes) 'jsonEncode refuses it',
      ];
      if (reportDiff.isEmpty) reportSame++;
      // 8-4 C: the requests taken after each call, together, in order
      final takenRows = [
        for (final r in taken) [r.t, r.start, r.end, r.reason, r.shadowName],
      ];
      final requestsOk = _deepSame(takenRows, report['recording_requests']);
      if (requestsOk) requestsSame++;
      for (final r in takenRows) {
        final reason = r[3] as String;
        final key = reason.startsWith('example:') ? 'examples' : reason;
        requestReasons[key] = (requestReasons[key] ?? 0) + 1;
      }
      final fn = report['fast_narrow'] as Map<String, dynamic>;
      for (final k in ['alerts', 'wct_wide_baseline', 'entries']) {
        for (final e in (fn[k] as List).cast<List>()) {
          fastNarrow[k] = [...(fastNarrow[k] as List? ?? []), '$name ${e[0]}'];
        }
      }
      fastNarrow['held'] =
          (fastNarrow['held'] as int? ?? 0) + (fn['held'] as int);
      baseline['${report['baseline_wide']}'] =
          (baseline['${report['baseline_wide']}'] ?? 0) + 1;
      if (report['small_signal'] == true) small[name] = report['patch_qrs_mv'];
      withheldOrHeld +=
          (report['gap_search_withheld'] as List).length +
          (report['vfvt_held'] as List).length;
      final bookDiff = _bookkeeping(dl, report);
      if (bookDiff.isEmpty) bookSame++;
      void add(String k, int n) => book[k] = (book[k] ?? 0) + n;
      for (final e in dl.beatCounts.entries) {
        add(e.key, e.value);
      }
      add('NSVT', dl.nsvt.length);
      add('long runs', dl.longRuns.length);
      add('couplets', dl.runs['couplets']!);
      add('triplets', dl.runs['triplets']!);
      add('bigeminy', dl.patterns['bigeminy']!);
      add('trigeminy', dl.patterns['trigeminy']!);
      add(
        'days of 200 beats',
        [
          for (final d in dl.dailyBeats.values)
            if (d.beats >= 200) d,
        ].length,
      );
      add('peak hours', dl.peakHourBurden == null ? 0 : 1);
      add('beat windows', dl.beatWindows);
      analysedWindows += dl.beatWindowsAnalysed;
      for (final e in dl.ectopyExamples) {
        examples[e.kind] = (examples[e.kind] ?? 0) + 1;
      }
      expect(
        bad,
        isEmpty,
        reason: '${bad.length} calls differ; the first: ${bad.take(3)}',
      );
      // munji-ai's report at the end of the case: the counts of the parts
      // ported, which no later part changes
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
      expect(
        bookDiff,
        isEmpty,
        reason: 'the beat bookkeeping (B); the first: ${bookDiff.take(3)}',
      );
      expect(
        reportDiff,
        isEmpty,
        reason: 'report() (8-4 B); the first: ${reportDiff.take(3)}',
      );
      expect(
        requestsOk,
        isTrue,
        reason:
            'recording requests (8-4 C): taken $takenRows, report '
            '${report['recording_requests']}',
      );
    });
  }

  test('totals', () {
    var calls = 0;
    final want = <String, int>{};
    final wantBeatCheck = <String, int>{};
    final byMethod = <String, int>{};
    for (final c in cases) {
      for (final call in (c['calls'] as List).cast<List>()) {
        if (!_ported.contains(call[0])) continue;
        calls++;
        byMethod[call[0] as String] = (byMethod[call[0]] ?? 0) + 1;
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
    // ignore: avoid_print
    print(
      '8-4 A. $ported calls ported (the golden file: $calls; by method '
      '$byMethod), $alerts alerts, $differing differ',
    );
    expect(ported, 8526, reason: 'calls ported (8-4 A)');
    expect(
      [
        byMethod['on_fast_narrow'],
        byMethod['on_patch_template'],
        byMethod['set_baseline'],
      ],
      [3, 28, 28],
      reason: 'on_fast_narrow, on_patch_template, set_baseline',
    );
    expect(alerts, 25, reason: 'alerts among them (8-4 A)');
  });

  test('8-4 B and C. report() and the recording requests', () {
    // ignore: avoid_print
    print(
      '8-4 B. report(): $reportSame of ${cases.length} cases the same; '
      'requests by reason $requestReasons; fast_narrow $fastNarrow; '
      'baseline_wide $baseline; small_signal $small; gap_search_withheld and '
      'vfvt_held entries $withheldOrHeld',
    );
    // ignore: avoid_print
    print(
      '8-4 C. recording requests: $requestsSame of ${cases.length} cases the '
      'same; $recordOnAlerts alerts of a RECORD_ON kind, $saveEcgSame with '
      'its save_ecg',
    );
    expect(reportSame, 26);
    expect(requestReasons, {
      'VF/VT': 3,
      'asystole': 2,
      'profound_bradycardia': 3,
      'WCT': 1,
      'fast_narrow': 1,
      'examples': 16,
    });
    expect(fastNarrow, {
      'alerts': ['synthetic/svt 170.0'],
      'entries': ['synthetic/svt 170.0', 'synthetic/svt_jitter 177.5'],
      'held': 0,
    });
    expect(baseline, {'true': 3, 'false': 20, 'null': 3});
    expect(small, {
      'synthetic/small': 0.3605038174715412,
      'cinc/f450s': 0.2585393708466782,
    });
    expect(withheldOrHeld, 0);
    expect(requestsSame, 26);
    expect(recordOnAlerts, 10);
    expect(saveEcgSame, 10);
  });

  test('B. the beat bookkeeping over the cases', () {
    // ignore: avoid_print
    print(
      'B. beat bookkeeping: $bookSame of ${cases.length} cases the same; '
      'in all $book, of the beat windows $analysedWindows analysed; '
      'examples $examples',
    );
    expect(bookSame, 26);
    expect(book, {
      'N': 8493,
      'PAC': 614,
      'PVC': 132,
      'NSVT': 1,
      'long runs': 0,
      'couplets': 0,
      'triplets': 0,
      'bigeminy': 5,
      'trigeminy': 0,
      'days of 200 beats': 25,
      'peak hours': 0,
      'beat windows': 752,
    });
    expect(examples, {'PAC': 8, 'PVC': 5, 'bigeminy': 2, 'NSVT': 1});
  });

  _probes();
  _probes84();
}

/// jsonEncode takes [v] (no NaN or infinity in it).
bool _encodes(Object? v) {
  try {
    jsonEncode(v);
    return true;
  } on JsonUnsupportedObjectError {
    return false;
  }
}

// ------------------------------------------------------------------ B

/// The beat bookkeeping of [dl] against munji-ai's stored [report]: the
/// fields that differ, each with both values; empty when every one is the
/// same.
List<String> _bookkeeping(DecisionLayer dl, Map<String, dynamic> report) {
  final diff = <String>[];
  void same(String field, Object? port, Object? golden) {
    if (!_deepSame(port, golden)) {
      diff.add('$field: port $port, golden $golden');
    }
  }

  same('beats', dl.beatCounts, report['beats']);
  same('pac_count', dl.beatCounts['PAC'], report['pac_count']);
  same('nsvt', dl.nsvt.length, report['nsvt']);
  List<List<Object>> runs(List<VtRun> r) => [
    for (final v in r) [v.start, v.end, v.beats, v.bpm],
  ];
  same('nsvt_runs', runs(dl.nsvt), report['nsvt_runs']);
  same('long_vt_runs', runs(dl.longRuns), report['long_vt_runs']);
  same('couplets', dl.runs['couplets'], report['couplets']);
  same('triplets', dl.runs['triplets'], report['triplets']);
  same('bigeminy', dl.patterns['bigeminy'], report['bigeminy_episodes']);
  same('trigeminy', dl.patterns['trigeminy'], report['trigeminy_episodes']);
  same('ectopy_examples', [
    for (final e in dl.ectopyExamples)
      {
        'kind': e.kind,
        'first_beat': e.firstBeat,
        'last_beat': e.lastBeat,
        'start': e.start,
        'end': e.end,
      },
  ], report['ectopy_examples']);
  final burden = report['pvc_burden'] as Map<String, dynamic>;
  same(
    'pvc_burden.daily',
    {
      for (final e in dl.dailyBeats.entries)
        if (e.value.beats >= 200)
          '${e.key}': {'beats': e.value.beats, 'pvc': e.value.pvc},
    },
    {
      for (final e in (burden['daily'] as Map).entries)
        e.key: {'beats': e.value['beats'], 'pvc': e.value['pvc']},
    },
  );
  final peak = dl.peakHourBurden;
  final goldenPeak = burden['peak_hour'] as Map?;
  same(
    'pvc_burden.peak_hour',
    peak == null
        ? null
        : {'t': peak.t, 'burden': peak.burden, 'beats': peak.beats},
    goldenPeak == null
        ? null
        : {
            't': goldenPeak['t'],
            'burden': goldenPeak['burden'],
            'beats': goldenPeak['beats'],
          },
  );
  // analysis_hours.beats: each count x WINDOW_STRIDE_SEC["beat"] / 3600
  const b = 10.0 / 3600.0;
  final hours = (report['analysis_hours'] as Map)['beats'] as Map;
  final analysed = dl.beatWindowsAnalysed * b;
  final poor = (dl.beatWindows - dl.beatWindowsAnalysed) * b;
  if (((hours['analysed'] as num) - analysed).abs() > 1e-9 ||
      ((hours['poor_signal'] as num) - poor).abs() > 1e-9) {
    diff.add('analysis_hours.beats: port $analysed, $poor; golden $hours');
  }
  return diff;
}

/// Lists element by element, maps key by key, numbers by value, the rest
/// with ==.
bool _deepSame(Object? a, Object? b) {
  if (a is List && b is List) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!_deepSame(a[i], b[i])) return false;
    }
    return true;
  }
  if (a is Map && b is Map) {
    if (a.length != b.length) return false;
    for (final k in a.keys) {
      if (!b.containsKey(k) || !_deepSame(a[k], b[k])) return false;
    }
    return true;
  }
  return a == b;
}

// ------------------------------------------------------------------ C

/// seq(parts): t from 0.0; for each part (n, step, pattern), for k from 0
/// to n - 1, t = t + step (the sum, in this order), then a beat at t with
/// pattern[k % pattern.length].
List<(double, T)> _seq<T>(List<(int, double, List<T>)> parts) {
  var t = 0.0;
  final out = <(double, T)>[];
  for (final (n, step, pattern) in parts) {
    for (var k = 0; k < n; k++) {
      t = t + step;
      out.add((t, pattern[k % pattern.length]));
    }
  }
  return out;
}

/// The calls: t = 10.0 x j for j = 2, 3, ... while t <= [end].
List<double> _callTimes(double end) => [
  for (var j = 2; 10.0 * j <= end; j++) 10.0 * j,
];

/// The beats of the window ending at [t]: t - 20.0 < time <= t.
List<(double, T)> _inWindow<T>(List<(double, T)> beats, double t) => [
  for (final b in beats)
    if (t - 20.0 < b.$1 && b.$1 <= t) b,
];

/// on_beats at every call time to [end]; not usable at the times in
/// [unusable]. Every alert row, in order.
List<List<Object?>> _beatsProbe(
  DecisionLayer dl,
  List<(double, String)> beats,
  double end, {
  Set<double> unusable = const {},
}) => [
  for (final t in _callTimes(end))
    ..._alertRows(
      dl.onBeats(
        t,
        unusable.contains(t) ? const [] : _inWindow(beats, t),
        usable: !unusable.contains(t),
      ),
    ),
];

/// on_template_beats at every call time to [end], usable, leads on.
List<List<Object?>> _templateProbe(
  DecisionLayer dl,
  List<(double, (bool, bool))> beats,
  double end,
) => [
  for (final t in _callTimes(end))
    ..._alertRows(
      dl.onTemplateBeats(
        t,
        [for (final (bt, (un, pl)) in _inWindow(beats, t)) (bt, un, pl)],
        usable: true,
        leadOff: false,
      ),
    ),
];

/// Rows exactly, t too; at not compared.
bool _sameRowsExact(List<List<Object?>> got, List<List<Object?>> want) {
  if (got.length != want.length) return false;
  for (var i = 0; i < got.length; i++) {
    if (got[i].length != 9 || want[i].length != 9) return false;
    for (var k = 0; k < 9; k++) {
      if (k != 4 && got[i][k] != want[i][k]) return false;
    }
  }
  return true;
}

typedef _Example = (String, double, double, double, double);

List<_Example> _examples(DecisionLayer dl) => [
  for (final e in dl.ectopyExamples)
    (e.kind, e.firstBeat, e.lastBeat, e.start, e.end),
];

void _probes() {
  var same = 0;
  void probe(String name, Map<String, (Object?, Object?)> Function() run) {
    test('C. $name', () {
      final fields = run();
      final diff = [
        for (final MapEntry(:key, value: (port, want)) in fields.entries)
          if (!_deepSame(port, want)) '$key: port $port, expected $want',
      ];
      final verdict = diff.isEmpty ? 'the same' : 'differs: ${diff.join('; ')}';
      // ignore: avoid_print
      print('C. $name: $verdict');
      if (diff.isEmpty) same++;
      expect(diff, isEmpty);
    });
  }

  const n = ['N'], v = ['PVC'];
  probe('P1 beats WCT', () {
    final dl = DecisionLayer();
    final rows = _beatsProbe(
      dl,
      _seq([(75, 0.8, n), (100, 0.4, v), (75, 0.8, n)]),
      170,
    );
    return {
      'alerts': (
        _sameRowsExact(rows, [
          [
            89.60000000000026,
            'WCT',
            'critical',
            'beats',
            null,
            'now',
            'symptoms',
            null,
            null,
          ],
        ]),
        true,
      ),
      'beatCounts': (dl.beatCounts, {'N': 150, 'PAC': 0, 'PVC': 100}),
      'longRuns': (
        [for (final r in dl.longRuns) (r.start, r.end, r.beats, r.bpm)],
        [(60.39999999999991, 100.00000000000041, 100, 149.99999999999812)],
      ),
      'nsvt': (dl.nsvt.length, 0),
      'dailyBeats': (
        {
          for (final e in dl.dailyBeats.entries)
            e.key: (e.value.beats, e.value.pvc),
        },
        {0: (250, 100)},
      ),
      'peakHourBurden': (dl.peakHourBurden, null),
      'beatWindows': ((dl.beatWindows, dl.beatWindowsAnalysed), (16, 16)),
      'vtActive at the end': (dl.ventricularActivity(), false),
    };
  });

  probe('P2 ectopy', () {
    final dl = DecisionLayer();
    final rows = _beatsProbe(
      dl,
      _seq([
        (10, 1.0, n),
        (2, 1.0, v),
        (10, 1.0, n),
        (3, 1.0, v),
        (10, 1.0, n),
        (4, 0.5, v),
        (10, 1.0, n),
        (6, 1.0, ['N', 'PVC']),
        (10, 1.0, n),
        (9, 1.0, ['N', 'N', 'PVC']),
        (10, 1.0, n),
        (1, 1.0, ['PAC']),
        (20, 1.0, n),
      ]),
      140,
    );
    return {
      'alerts': (rows.length, 0),
      'beatCounts': (dl.beatCounts, {'N': 89, 'PAC': 1, 'PVC': 15}),
      'runs': (dl.runs, {'couplets': 1, 'triplets': 1}),
      'nsvt': (
        [for (final r in dl.nsvt) (r.start, r.end, r.beats, r.bpm)],
        [(35.5, 37.0, 4, 120.0)],
      ),
      'patterns': (dl.patterns, {'bigeminy': 1, 'trigeminy': 1}),
      'ectopyExamples': (
        _examples(dl),
        <_Example>[
          ('couplet', 11.0, 12.0, 9.0, 19.0),
          ('triplet', 23.0, 25.0, 21.0, 31.0),
          ('NSVT', 35.5, 37.0, 33.5, 43.5),
          ('PVC', 49.0, 49.0, 47.0, 57.0),
          ('bigeminy', 48.0, 53.0, 46.0, 56.0),
          ('trigeminy', 64.0, 72.0, 62.0, 72.0),
          ('PAC', 83.0, 83.0, 81.0, 91.0),
        ],
      ),
      'days of 200 beats': (
        dl.dailyBeats.values.where((d) => d.beats >= 200).length,
        0,
      ),
      'beatWindows': ((dl.beatWindows, dl.beatWindowsAnalysed), (13, 13)),
    };
  });

  probe('P3 unusable', () {
    final dl = DecisionLayer();
    final rows = _beatsProbe(
      dl,
      _seq([
        (20, 1.0, n),
        (40, 1.0, ['N', 'PVC']),
        (20, 1.0, n),
      ]),
      90,
      unusable: {40.0},
    );
    return {
      'alerts': (rows.length, 0),
      'beatCounts': (dl.beatCounts, {'N': 60, 'PAC': 0, 'PVC': 20}),
      'patterns': (dl.patterns['bigeminy'], 2),
      'ectopyExamples': (
        _examples(dl),
        <_Example>[
          ('PVC', 22.0, 22.0, 20.0, 30.0),
          ('bigeminy', 21.0, 26.0, 19.0, 29.0),
        ],
      ),
      'beatWindows': ((dl.beatWindows, dl.beatWindowsAnalysed), (8, 7)),
    };
  });

  probe('P4 hour', () {
    final dl = DecisionLayer();
    final rows = _beatsProbe(
      dl,
      _seq([
        (3700, 1.0, [...List.filled(9, 'N'), 'PVC']),
      ]),
      3700,
    );
    final peak = dl.peakHourBurden;
    return {
      'alerts': (rows.length, 0),
      'beatCounts': (dl.beatCounts, {'N': 3330, 'PAC': 0, 'PVC': 370}),
      'ectopyExamples': (
        _examples(dl),
        <_Example>[('PVC', 10.0, 10.0, 8.0, 18.0)],
      ),
      'peakHourBurden': (
        peak == null ? null : (peak.t, peak.burden, peak.beats),
        (3550.0, 0.1, 3550),
      ),
      'dailyBeats': (
        {
          for (final e in dl.dailyBeats.entries)
            e.key: (e.value.beats, e.value.pvc),
        },
        {0: (3700, 370)},
      ),
      'beatWindows': ((dl.beatWindows, dl.beatWindowsAnalysed), (369, 369)),
    };
  });

  List<(double, (bool, bool))> template((bool, bool) middle) => _seq([
    (50, 0.8, [(false, true)]),
    (100, 0.4, [middle]),
    (50, 0.8, [(false, true)]),
  ]);

  probe('P5 template WCT', () {
    final dl = DecisionLayer();
    final rows = _templateProbe(dl, template((true, true)), 120);
    return {
      'alerts': (
        _sameRowsExact(rows, [
          [
            69.99999999999999,
            'WCT',
            'critical',
            'template',
            null,
            'now',
            'symptoms',
            null,
            null,
          ],
        ]),
        true,
      ),
      'vtActive at the end': (dl.ventricularActivity(), false),
    };
  });

  probe('P6 template not sized', () {
    final dl = DecisionLayer();
    final rows = _templateProbe(dl, template((true, false)), 120);
    return {
      'alerts': (rows.length, 0),
      'vtActive at the end': (dl.ventricularActivity(), false),
    };
  });

  test('C. probes', () {
    // ignore: avoid_print
    print('C. probes: $same of 6 the same');
    expect(same, 6);
  });
}

/// The decision layer's inputs ported so far.
const _ported = {
  'on_shockable',
  'on_rhythm',
  'on_rate',
  'on_beat_check',
  'flush',
  'on_beats',
  'on_template_beats',
  'on_fast_narrow',
  'on_patch_template',
  'set_baseline',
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

/// export/app_golden_v2.py _de, for on_beats: [t, [[time_s, class]]] and
/// usable.
List<Alert> _onBeats(DecisionLayer dl, List args, Map<String, Object?> kw) {
  _onlyKnown(kw, const {'usable'});
  expect(args.length, 2, reason: 'on_beats args');
  return dl.onBeats(_num(args[0]), [
    for (final b in (args[1] as List).cast<List>())
      (_num(b[0]), b[1] as String),
  ], usable: kw['usable'] as bool? ?? true);
}

/// export/app_golden_v2.py _de, for on_template_beats: [t, [[time_s, unlike,
/// plausible]]] and usable, lead_off.
List<Alert> _onTemplateBeats(
  DecisionLayer dl,
  List args,
  Map<String, Object?> kw,
) {
  _onlyKnown(kw, const {'usable', 'lead_off'});
  expect(args.length, 2, reason: 'on_template_beats args');
  return dl.onTemplateBeats(
    _num(args[0]),
    [
      for (final b in (args[1] as List).cast<List>())
        (_num(b[0]), b[1] as bool, b[2] as bool),
    ],
    usable: kw['usable'] as bool? ?? true,
    leadOff: kw['lead_off'] as bool?,
  );
}

/// export/app_golden_v2.py _de, for on_fast_narrow: [[[kind, t, info]]] and
/// usable, lead_off; a null in info is NaN, as the decoder makes it.
List<Alert> _onFastNarrow(
  DecisionLayer dl,
  List args,
  Map<String, Object?> kw,
) {
  _onlyKnown(kw, const {'usable', 'lead_off'});
  expect(args.length, 1, reason: 'on_fast_narrow args');
  return dl.onFastNarrow(
    [
      for (final e in (args[0] as List).cast<List>())
        FastNarrowEvent(e[0] as String, _num(e[1]), {
          for (final MapEntry(:key, :value)
              in (e[2] as Map).cast<String, Object?>().entries)
            key: value ?? double.nan,
        }),
    ],
    usable: kw['usable'] as bool? ?? true,
    leadOff: kw['lead_off'] as bool?,
  );
}

/// export/app_golden_v2.py _de, for on_patch_template: [t, qrs_mv], qrs_mv
/// null or a number.
List<Alert> _onPatchTemplate(
  DecisionLayer dl,
  List args,
  Map<String, Object?> kw,
) {
  _onlyKnown(kw, const {});
  expect(args.length, 2, reason: 'on_patch_template args');
  return dl.onPatchTemplate(_num(args[0]), (args[1] as num?)?.toDouble());
}

/// set_baseline: [wide, p_wide]; it returns nothing (no alert).
List<Alert> _setBaseline(DecisionLayer dl, List args, Map<String, Object?> kw) {
  _onlyKnown(kw, const {});
  expect(args.length, inInclusiveRange(1, 2), reason: 'set_baseline args');
  dl.setBaseline(
    args[0] as bool,
    args.length > 1 ? (args[1] as num?)?.toDouble() : null,
  );
  return [];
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

// ------------------------------------------------------------------ 8-4 D

/// ev(kind, t): the probes' event, its info changed by [change].
FastNarrowEvent _ev(
  String kind,
  double t, [
  Map<String, Object?> change = const {},
]) => FastNarrowEvent(kind, t, {
  'bpm': 160.0,
  'share': 1.0,
  'vt_run': 0,
  'regular_ms': 2.0,
  'lorenz': -0.97,
  'organized': false,
  'start_drop': 0.26,
  'onset_drop': 0.53,
  'rate_before': 75.0,
  ...change,
});

/// An event's info as the report holds it: null for NaN.
Map<String, Object?> _plainInfo(FastNarrowEvent e) => {
  for (final MapEntry(:key, :value) in e.info.entries)
    key: value is double && !value.isFinite ? null : value,
};

/// Each alert as [t, kind, severity, source, detail, evidence].
List<List<Object?>> _full(List<Alert> alerts) => [
  for (final a in alerts)
    [a.t, a.kind, a.severity, a.source, a.detail, a.evidence],
];

const _fnDetail =
    'fast regular heartbeat with the usual beat shape (possible SVT); a '
    'doctor should confirm on an ECG';
const _wctBaselineDetail =
    'wide-complex tachycardia, possible VT: a sudden fast regular rhythm in '
    'a patient whose own beat is wide (bundle branch block or paced)';
const _smallDetail =
    'the heartbeat signal is small; move the patch to its place and press '
    'it on firmly';
const _persistentDetail =
    'the heartbeat signal stays small; heart-rate alerts are less reliable '
    'for this patient';

/// The report's fast_narrow with nothing in it but [held] and what is given.
Map<String, Object?> _fn({
  List<Object?> alerts = const [],
  List<Object?> wct = const [],
  List<Object?> entries = const [],
  int held = 0,
}) => {
  'alerts': alerts,
  'wct_wide_baseline': wct,
  'entries': entries,
  'held': held,
};

void _probes84() {
  var same = 0;
  void probe(String name, Map<String, (Object?, Object?)> Function() run) {
    test('8-4 D. $name', () {
      final fields = run();
      final diff = [
        for (final MapEntry(:key, value: (port, want)) in fields.entries)
          if (!_deepSame(port, want)) '$key: port $port, expected $want',
      ];
      final verdict = diff.isEmpty ? 'the same' : 'differs: ${diff.join('; ')}';
      // ignore: avoid_print
      print('8-4 D. $name: $verdict');
      if (diff.isEmpty) same++;
      expect(diff, isEmpty);
    });
  }

  List<String> outcomes(DecisionLayer dl) => [
    for (final e in dl.fastNarrowLog) e.outcome,
  ];

  probe('R1 held: signal', () {
    final dl = DecisionLayer();
    final alerts = [
      ...dl.onFastNarrow([_ev('alert', 100.0)], usable: false, leadOff: false),
      ...dl.onFastNarrow([_ev('alert', 102.5)], usable: true, leadOff: true),
    ];
    final r = dl.report();
    return {
      'alerts': (_full(alerts), <Object?>[]),
      'outcomes': (outcomes(dl), ['held: signal', 'held: signal']),
      'fast_narrow': (r['fast_narrow'], _fn(held: 2)),
      'recording_requests': (r['recording_requests'], <Object?>[]),
    };
  });

  probe('R2 held: WCT open', () {
    final dl = DecisionLayer();
    final beats = _seq([
      (75, 0.8, const ['N']),
      (100, 0.4, const ['PVC']),
    ]);
    final alerts = [
      for (var j = 2; j <= 10; j++)
        ...dl.onBeats(10.0 * j, _inWindow(beats, 10.0 * j)),
      ...dl.onFastNarrow([_ev('alert', 100.0)], usable: true, leadOff: false),
    ];
    final r = dl.report();
    return {
      'alerts': (
        _full(alerts),
        [
          [
            89.60000000000026,
            'WCT',
            'critical',
            'beats',
            'wide-complex tachycardia, possible VT: ventricular beats held '
                'for 30 s',
            {
              'pvc_fraction': 0.9866666666666667,
              'bpm': 149.99999999999824,
              'save_ecg': {
                'start': 59.600000000000264,
                'end': 119.60000000000026,
              },
              'caregiver': 'now',
              'advice': 'symptoms',
            },
          ],
        ],
      ),
      'outcomes': (outcomes(dl), ['held: ventricular']),
      'fast_narrow': (r['fast_narrow'], _fn(held: 1)),
      'recording_requests': (
        r['recording_requests'],
        [
          [
            89.60000000000026,
            59.600000000000264,
            119.60000000000026,
            'WCT',
            null,
          ],
        ],
      ),
      'vtActive': (dl.vtActive, true),
    };
  });

  probe('R3 held: shock window', () {
    final dl = DecisionLayer();
    final alerts = [
      ...dl.onShockable(100.0, 0.9, leadOff: false),
      ...dl.onFastNarrow([_ev('alert', 100.0)], usable: true, leadOff: false),
    ];
    final r = dl.report();
    return {
      'alerts': (_full(alerts), <Object?>[]),
      'outcomes': (outcomes(dl), ['held: ventricular']),
      'fast_narrow': (r['fast_narrow'], _fn(held: 1)),
      'recording_requests': (r['recording_requests'], <Object?>[]),
      'vtActive': (dl.vtActive, false),
    };
  });

  probe('R4 wide baseline', () {
    final dl = DecisionLayer();
    dl.setBaseline(true, 0.93);
    final first = _ev('alert', 100.0, {'rate_before': double.nan});
    final report = _ev('report', 105.0), last = _ev('alert', 107.5);
    final alerts = [
      ...dl.onFastNarrow([first], usable: true, leadOff: false),
      ...dl.onFastNarrow([report], usable: true, leadOff: false),
      ...dl.onFastNarrow([last], usable: true, leadOff: false),
    ];
    final r = dl.report();
    return {
      'alerts': (
        _full(alerts),
        [
          [
            100.0,
            'WCT',
            'critical',
            'fast_narrow+baseline',
            _wctBaselineDetail,
            {
              'bpm': 160.0,
              'onset_drop': 0.53,
              'rate_before': null,
              'regular_ms': 2.0,
              'lorenz': -0.97,
              'share': 1.0,
              'baseline': 'wide',
              'p_wide': 0.93,
              'save_ecg': {'start': 70.0, 'end': 130.0},
              'caregiver': 'now',
              'advice': 'symptoms',
            },
          ],
        ],
      ),
      'outcomes': (
        outcomes(dl),
        ['sent: WCT (wide baseline)', 'entered', 'entered: WCT open'],
      ),
      'fast_narrow': (
        r['fast_narrow'],
        _fn(
          wct: [
            [100.0, _plainInfo(first)],
          ],
          entries: [
            [105.0, _plainInfo(report)],
            [107.5, _plainInfo(last)],
          ],
        ),
      ),
      'recording_requests': (
        r['recording_requests'],
        [
          [100.0, 70.0, 130.0, 'WCT', null],
        ],
      ),
      'baselineWide': (dl.baselineWide, true),
      'vtActive': (dl.vtActive, true),
    };
  });

  probe('R5 rate alert open', () {
    final dl = DecisionLayer();
    final beats = [for (var b = 0; b < 50000; b += 79) b];
    final alerts = <Alert>[];
    var lastFinal = 0;
    for (var e = 625; e <= 50000; e += 625) {
      if (e >= 5000 && (e - 5000) % 2500 == 0) {
        final s = e - 5000, fin = s + 2500;
        alerts.addAll(
          dl.onBeatCheck(
            BeatUpdate(
              e / 250,
              [
                for (final b in beats)
                  if (b >= lastFinal && b < fin) b,
              ],
              [(s, e)],
              fin,
            ),
          ),
        );
        lastFinal = fin;
      }
      if (e >= 10000) {
        alerts.addAll(
          dl.onRate(
            e / 250,
            reportFromBeats(beats, e - 10000, e),
            usable: true,
            leadOff: false,
            complete: true,
          ),
        );
      }
    }
    final taken = <List<Object?>>[];
    List<Object?> take() => [
      for (final q in dl.takeRecordingRequests())
        [q.t, q.start, q.end, q.reason, q.shadowName],
    ];
    taken.add(take());
    final event = _ev('alert', 200.0);
    alerts.addAll(dl.onFastNarrow([event], usable: true, leadOff: false));
    taken.add(take());
    taken.add(take());
    final r = dl.report();
    return {
      'alerts': (
        _full(alerts),
        [
          [
            40.0,
            'sustained_tachycardia',
            'warning',
            'rate',
            'heart rate 190, held 30 s',
            {
              'value': 189.87341772151902,
              'notify': 'urgent',
              'delay_s': 10.0,
              'caregiver': 'ask_patient_first',
              'advice': 'symptoms',
            },
          ],
        ],
      ),
      'outcomes': (outcomes(dl), ['entered: rate alert open']),
      'fast_narrow': (
        r['fast_narrow'],
        _fn(
          entries: [
            [200.0, _plainInfo(event)],
          ],
        ),
      ),
      'taken': (
        taken,
        [
          <Object?>[],
          [
            [200.0, 170.0, 230.0, 'fast_narrow', null],
          ],
          <Object?>[],
        ],
      ),
      'recording_requests': (
        r['recording_requests'],
        [
          [200.0, 170.0, 230.0, 'fast_narrow', null],
        ],
      ),
      'vtActive': (dl.vtActive, false),
    };
  });

  probe('R6 template passed over', () {
    final dl = DecisionLayer();
    final event = _ev('alert', 100.0, {'rate_before': double.nan});
    final alerts = dl.onFastNarrow([
      _ev('template', 90.0),
      event,
    ], usable: true);
    final r = dl.report();
    return {
      'alerts': (
        _full(alerts),
        [
          [
            100.0,
            'fast_narrow',
            'warning',
            'fast_narrow',
            _fnDetail,
            {
              'bpm': 160.0,
              'onset_drop': 0.53,
              'rate_before': null,
              'regular_ms': 2.0,
              'lorenz': -0.97,
              'share': 1.0,
              'save_ecg': {'start': 70.0, 'end': 130.0},
              'caregiver': 'ask_patient_first',
              'advice': 'symptoms',
            },
          ],
        ],
      ),
      'outcomes': (outcomes(dl), ['sent']),
      'fast_narrow': (
        r['fast_narrow'],
        _fn(
          alerts: [
            [100.0, _plainInfo(event)],
          ],
        ),
      ),
      'recording_requests': (
        r['recording_requests'],
        [
          [100.0, 70.0, 130.0, 'fast_narrow', null],
        ],
      ),
    };
  });

  probe('R7 small templates', () {
    final dl = DecisionLayer();
    final alerts = [
      for (final (t, q) in const [
        (40.0, 0.29951),
        (140.0, 0.3504),
        (190.0, 0.31234),
        (240.0, 0.8),
        (340.0, 0.2),
        (400.0, null),
        (410.0, double.nan),
      ])
        ...dl.onPatchTemplate(t, q),
    ];
    final r = dl.report();
    return {
      'alerts': (
        _full(alerts),
        [
          [
            40.0,
            'small_signal',
            'info',
            'device',
            _smallDetail,
            {'qrs_mv': 0.3, 'limit_mv': 0.5, 'try': 1, 'audience': 'patient'},
          ],
          [
            140.0,
            'small_signal_persistent',
            'info',
            'device',
            _persistentDetail,
            {
              'qrs_mv': 0.35,
              'limit_mv': 0.5,
              'try': 2,
              'audience': 'caregiver',
            },
          ],
          [
            340.0,
            'small_signal',
            'info',
            'device',
            _smallDetail,
            {'qrs_mv': 0.2, 'limit_mv': 0.5, 'try': 1, 'audience': 'patient'},
          ],
        ],
      ),
      'patchQrsMv': (dl.patchQrsMv, 0.2),
      'small_signal': (r['small_signal'], true),
      'recording_requests': (r['recording_requests'], <Object?>[]),
    };
  });

  test('8-4 D. probes', () {
    // ignore: avoid_print
    print('8-4 D. probes: $same of 7 the same');
    expect(same, 7);
  });
}
