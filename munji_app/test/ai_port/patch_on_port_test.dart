import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/ai/ai_signal.dart';
import 'package:munji_app/ai/beat_match.dart' as bm;
import 'package:munji_app/ai/p_wave.dart' as pw;
import 'package:munji_app/ai/patch_on.dart';

import 'golden_v2_feed.dart';
import 'patch_on_check.dart';

/// Patch-on on its own (lib/ai/patch_on.dart, beat_match.dart and
/// p_wave.dart's 7-4 parts) against munji-ai (munji_ai/data/template_pairs.py,
/// rules/beat_match.py, rules/p_wave.py, inference/app_reference.py
/// _patch_on; munji_ai 0a368cb), on its golden files, read where they are,
/// never copied here:
///
///   flutter test test/ai_port/patch_on_port_test.dart
///
/// MUNJI_RE_GOLDEN  exports/rate_engine_golden.json: each case's filtered
///                  signal and the P wave learnt on it (p_wave)
/// MUNJI_RE_PROBE   exports/rate_engine_probe.json: the three heart-block
///                  cases' signals and P waves
/// MUNJI_GOLDEN     exports/app_reference_golden.json (version 1): each
///                  case's patch_on, on the same signal
/// MUNJI_GOLDEN_V2  exports/app_reference_golden_v2.json: its cases, for
///                  the correlations and the time of every search (C and D)
/// (default: munji-ai beside this repository's folder)
///
/// A. The search table on each signal of the rate engine's golden file, as
///    AiSignal runs it (PatchOnSearch.tick at each 625-sample tick, nothing
///    missing): where the template is, how many searches, searched_to and t
///    the version 1 golden's exactly; qrs_mv the version 1 golden's
///    exactly; the P wave the rate engine golden's p_wave exactly (toJson:
///    every number bit for bit; null where it is null).
/// B. fromSignal on the whole signal of each heart-block case of the probe
///    file: its stored P wave exactly.
/// C. The correlations: every one bestCorrEach takes (corrWatch), in A, B
///    and the version 2 golden's cases through AiSignal (golden_v2_feed.dart,
///    standInModels: patch-on reads no model but the wide baseline), with
///    every shift's correlation (bestCorr on that shift alone): how close
///    the best one comes to beat_match.CAL_MATCH (0.90), and how close the
///    second-best shift comes to the best. Written out; one nearer than
///    1e-9 to either is a failure (the sums' order could decide it).
/// D. The time of each search on this computer (debug test run): the
///    40 s one and the longest.
/// E. Template.fromJson gives back toJson and refuses another version, a
///    waveform one sample short and a value that is not finite.
///
/// Expected (18 December 2026, written before the first run; the task
/// file's, 7-4):
///   A. 17 of 17 cases the same: the template in [0, 10] at 40 s in 15,
///      none after 7 searches in cinc/a142s and cinc/a103l; the P wave the
///      stored one in 17 of 17 (14 with a P wave, 3 null); qrs_mv the
///      version 1 golden's in 17 of 17.
///   B. 3 of 3.
///   C. munji-ai (Python, the same searches): the nearest correlation to
///      0.90 is 0.0076 from it, the smallest gap between the best shift and
///      the next 7.7e-5. Here: about the same, none under 1e-9.
///   D. Written out.
///   E. As described.
///
/// Result (18 December 2026, munji_ai 068b3a6, a Windows computer, debug
/// test run; the first run, then C's figures split by test, the same):
///   A. 17 of 17 the same: found 15, each [0, 10] at 40 s; cinc/a142s and
///      cinc/a103l none after 7 searches (to 268 s); the P wave the stored
///      one in 17 of 17 (14 learnt, 3 null); qrs_mv exactly in 17. As
///      expected.
///   B. 3 of 3.
///   C. A: 1,880 correlations, the nearest 7.621e-3 from 0.90, the smallest
///      gap between shifts 7.725e-5 (munji-ai's 0.0076 and 7.7e-5); B:
///      1,814, 4.007e-4 and 1.923e-5; version 2: 4,120, 5.165e-4 and
///      7.558e-5. None under 1e-9. Version 2: 31 records, the golden's in
///      every key but p_wide and wide (the stand-in model here).
///   D. This file alone: the 40 s search 1 to 66 ms (median 17); the
///      longest, cinc/a142s to 268 s, 10 ms.
///   E. As described.
///
/// 7-7b: the SVT tracker runs in AiSignal, so C's version 2 records have
/// tracker_template, compared as every other key (withoutTracker is gone),
/// and C's correlations include the tracker's (beat_match.match calls
/// bestCorrEach).
/// Expected (19 December 2026, written before the first run; the task
/// file's, 7-7b): A, B, D and E as before; C: 31 records the golden's, 28
/// of them with tracker_template (none in cinc/a142s, cinc/a103l and
/// cinc/t106s); every correlation still 1e-9 or more from 0.90 and from
/// the next shift.
/// Result (19 December 2026, munji_ai 4da96f1, a macOS computer, the whole
/// flutter test run): A, B, D and E as before (A 17 of 17, B 3 of 3). C:
/// 31 records the golden's, tracker_template included, 28 with it; the
/// version 2 correlations 5,734 (4,120 before, the tracker's now in), the
/// nearest still 5.165e-4 from 0.90, the smallest gap between shifts
/// 3.659e-5; A's and B's as before. None under 1e-9. As expected.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final env = Platform.environment;
  File at(String key, String name) =>
      File(env[key] ?? '../../../munji-ai/exports/$name');
  final reFile = at('MUNJI_RE_GOLDEN', 'rate_engine_golden.json');
  final probeFile = at('MUNJI_RE_PROBE', 'rate_engine_probe.json');
  final v1File = at('MUNJI_GOLDEN', 'app_reference_golden.json');
  final v2File = at('MUNJI_GOLDEN_V2', 'app_reference_golden_v2.json');

  test('E. Template: toJson and fromJson', () {
    final w = Float64List.fromList([
      for (var i = 0; i < bm.sizes(250).len; i++) math.sin(i / 7),
    ]);
    final t = bm.Template(waveform: w, fs: 250, start: 10.0, end: 20.0);
    final back = bm.Template.fromJson(
      jsonDecode(jsonEncode(t.toJson())) as Map<String, dynamic>,
    );
    expect(back.toJson(), t.toJson());
    Map<String, dynamic> changed(void Function(Map<String, dynamic>) f) {
      final d = jsonDecode(jsonEncode(t.toJson())) as Map<String, dynamic>;
      f(d);
      return d;
    }

    for (final d in [
      changed((d) => d['version'] = 2),
      changed((d) => (d['waveform'] as List).removeLast()),
      changed((d) => (d['waveform'] as List)[3] = null),
    ]) {
      expect(() => bm.Template.fromJson(d), throwsFormatException);
    }
  });

  final missing = [
    for (final f in [reFile, probeFile, v1File, v2File])
      if (!f.existsSync()) f.path,
  ];
  if (missing.isNotEmpty) {
    test(
      'patch-on against the golden files',
      () {},
      skip:
          'no golden file at ${missing.join(', ')} (set MUNJI_RE_GOLDEN, '
          'MUNJI_RE_PROBE, MUNJI_GOLDEN, MUNJI_GOLDEN_V2)',
    );
    return;
  }

  final re = jsonDecode(reFile.readAsStringSync()) as Map<String, dynamic>;
  final probe =
      jsonDecode(probeFile.readAsStringSync()) as Map<String, dynamic>;
  final v1 = jsonDecode(v1File.readAsStringSync()) as Map<String, dynamic>;
  final v1PatchOn = {
    for (final c in (v1['cases'] as List).cast<Map<String, dynamic>>())
      c['name'] as String: (c['expected'] as Map)['patch_on'] as Map,
  };

  // C: every correlation bestCorrEach takes, while a test runs, by test
  final watch = <String, _Watch>{};
  setUp(() => bm.corrWatch = null);
  tearDown(() => bm.corrWatch = null);
  void watching(String what) => bm.corrWatch = (watch[what] = _Watch()).see;
  // D: each search's time, by its length in seconds
  final times = <(String, double, double)>[];

  test('A. the search table on the rate engine golden signals', () {
    watching('A');
    var same = 0, found = 0, pWaves = 0;
    final cases = (re['cases'] as List).cast<Map<String, dynamic>>();
    for (final c in cases) {
      final name = c['name'] as String;
      final x = _signalOf(c);
      final search = PatchOnSearch();
      PatchOnFound? got;
      for (var e = AiSignal.tick; e <= x.length; e += AiSignal.tick) {
        final before = search.searches;
        final clock = Stopwatch()..start();
        final f = search.tick(e, x, (_, _) => false, (_) => 0.0);
        clock.stop();
        if (search.searches > before) {
          times.add((
            name,
            search.searchedTo!,
            clock.elapsedMicroseconds / 1e3,
          ));
        }
        if (f != null) got = f;
        if (!search.searching) break;
      }
      final mine = search.toJson();
      final want = v1PatchOn[name]!;
      final diffs = <String>[];
      for (final k in const ['found', 'searches', 'searched_to', 't']) {
        if (mine[k] != want[k]) diffs.add('$k ${mine[k]}, expected ${want[k]}');
      }
      final stretch = mine['stretch'] as List?;
      final wantStretch = want['stretch'] as List?;
      if (!_sameList(stretch, wantStretch)) {
        diffs.add('stretch $stretch, expected $wantStretch');
      }
      if (search.qrsMv != (want['qrs_mv'] as num?)?.toDouble()) {
        diffs.add('qrs_mv ${search.qrsMv}, expected ${want['qrs_mv']}');
      }
      final stored = c['p_wave'] as Map<String, dynamic>?;
      final p = got?.pWave;
      if ((p == null) != (stored == null)) {
        diffs.add('p_wave ${p != null}, expected ${stored != null}');
      } else if (p != null && !_sameJson(p.toJson(), stored!)) {
        diffs.add('p_wave not the stored one, bit for bit');
      }
      if (search.found) found++;
      if (p != null) pWaves++;
      if (diffs.isEmpty) {
        same++;
      } else {
        // ignore: avoid_print
        print('  A. $name: ${diffs.join('; ')}');
      }
      // ignore: avoid_print
      print(
        '  A. $name: ${search.found ? 'template ${mine['stretch']} at '
                  '${mine['t']} s' : 'no template'} after ${search.searches} '
        'searches; P wave ${p == null ? 'null' : 'learnt'}',
      );
    }
    // ignore: avoid_print
    print('A. $same of ${cases.length} the same; found $found, P wave $pWaves');
    expect(same, cases.length);
    expect([cases.length, found, pWaves], [17, 15, 14]);
  });

  test('B. fromSignal on the probe file\'s heart-block cases', () {
    watching('B');
    var same = 0, n = 0;
    for (final c in (probe['cases'] as List).cast<Map<String, dynamic>>()) {
      if (c['p_wave'] == null) continue;
      n++;
      final p = pw.fromSignal(_signalOf(c), 250);
      final ok =
          p != null &&
          _sameJson(p.toJson(), c['p_wave'] as Map<String, dynamic>);
      if (ok) same++;
      // ignore: avoid_print
      print('  B. ${c['name']}: ${ok ? 'the stored P wave' : 'differs: $p'}');
    }
    // ignore: avoid_print
    print('B. $same of $n');
    expect(n, 3);
    expect(same, n);
  });

  test('C. the version 2 cases through AiSignal (correlations, times)', () {
    watching('version 2');
    final v2 = jsonDecode(v2File.readAsStringSync()) as Map<String, dynamic>;
    var records = 0, withTracker = 0;
    for (final c in (v2['cases'] as List).cast<Map<String, dynamic>>()) {
      final input = c['input'] as Map<String, dynamic>;
      final sig = AiSignal(standInModels);
      feedEvents(
        sig,
        goldenEventList(
          base64.decode(input['packets_b64'] as String),
          input['arrivals'] as List,
          input['events'] as List,
        ),
      );
      sig.finish();
      final got = [
        for (final p in [...sig.patchOns, sig.patchOn]) p,
      ];
      records += got.length;
      for (final p in got) {
        if (p.trackerTemplate != null) withTracker++;
      }
      final want = [
        for (final r in (c['expected'] as Map)['patch_on'] as List) r as Map,
      ];
      // with the stand-in wide baseline, every key but p_wide and wide
      // (tracker_template too: the SVT tracker reads no model, 7-7b)
      final mine = [
        for (final p in got)
          {
            for (final e in p.toJson().entries)
              if (e.key != 'p_wide' && e.key != 'wide') e.key: e.value,
          },
      ];
      final theirs = [
        for (final r in want)
          {
            for (final e in r.entries)
              if (e.key != 'p_wide' && e.key != 'wide') e.key: e.value,
          },
      ];
      expect(
        goldenClose(theirs, mine, patchOnTolerance),
        isTrue,
        reason: '${c['name']}: $mine, expected $theirs',
      );
    }
    // ignore: avoid_print
    print(
      'C. version 2: $records patch-on records in the 26 cases, '
      '$withTracker with tracker_template',
    );
    expect(records, 31);
    expect(withTracker, 28);
  });

  test('C. the correlations (A, B and version 2) and D. the times', () {
    expect(watch.keys, ['A', 'B', 'version 2']);
    for (final MapEntry(key: what, value: w) in watch.entries) {
      // ignore: avoid_print
      print(
        'C. $what: ${w.calls} correlations (${w.shifts} shifts): the '
        'nearest to ${bm.calMatch} is '
        '${w.nearMatch.toStringAsExponential(3)} from it (${w.nearMatchAt}); '
        'the smallest gap between the best shift and the next '
        '${w.nearShift.toStringAsExponential(3)}',
      );
      expect(w.calls, greaterThan(0));
      expect(w.nearMatch, greaterThanOrEqualTo(1e-9));
      expect(w.nearShift, greaterThanOrEqualTo(1e-9));
    }
    times.sort((a, b) => a.$2.compareTo(b.$2));
    final first = [
      for (final t in times)
        if (t.$2 == 40.0) t.$3,
    ];
    final last = times.reduce((a, b) => b.$2 > a.$2 ? b : a);
    first.sort();
    // ignore: avoid_print
    print(
      'D. ${times.length} searches in A: the 40 s one '
      '${first.first.toStringAsFixed(0)} to '
      '${first.last.toStringAsFixed(0)} ms (median '
      '${first[first.length ~/ 2].toStringAsFixed(0)}); the longest '
      '(${last.$1}, to ${last.$2} s) ${last.$3.toStringAsFixed(0)} ms',
    );
    for (final (name, to, ms) in times.where((t) => t.$2 > 40.0)) {
      // ignore: avoid_print
      print('  D. $name: to $to s, ${ms.toStringAsFixed(0)} ms');
    }
  });
}

/// The correlations bestCorrEach takes: how near the decisions they come.
class _Watch {
  int calls = 0, shifts = 0;
  double nearMatch = double.infinity, nearShift = double.infinity;
  String nearMatchAt = '';

  void see(List<double> ext, List<double> tpl) {
    calls++;
    final n = tpl.length;
    final c = <double>[
      for (var k = 0; k + n <= ext.length; k++)
        bm.bestCorr(ext.sublist(k, k + n), tpl).$1,
    ];
    shifts += c.length;
    final (best, at) = bm.bestCorr(ext, tpl);
    expect(best, c[at], reason: 'a shift alone gives its correlation');
    final d = (best - bm.calMatch).abs();
    if (d < nearMatch) {
      nearMatch = d;
      nearMatchAt = 'r $best';
    }
    var second = double.negativeInfinity;
    for (var k = 0; k < c.length; k++) {
      if (k != at && c[k] > second) second = c[k];
    }
    if (c.length > 1) nearShift = math.min(nearShift, best - second);
  }
}

/// A case's signal: float64, little-endian, base64 (as
/// rate_engine_port_test.dart reads it).
Float64List _signalOf(Map<String, dynamic> c) {
  final bytes = base64Decode(c['signal_b64'] as String);
  final data = ByteData.sublistView(bytes);
  return Float64List.fromList([
    for (var i = 0; i < bytes.length ~/ 8; i++)
      data.getFloat64(8 * i, Endian.little),
  ]);
}

bool _sameList(List? a, List? b) {
  if (a == null || b == null) return a == b;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if ((a[i] as num).toDouble() != (b[i] as num).toDouble()) return false;
  }
  return true;
}

/// A toJson against a stored dict: the same keys, every number exactly.
bool _sameJson(Map<String, Object?> mine, Map<String, dynamic> stored) {
  if (mine.keys.toSet().difference(stored.keys.toSet()).isNotEmpty ||
      stored.keys.length != mine.keys.length) {
    return false;
  }
  for (final k in mine.keys) {
    final a = mine[k], b = stored[k];
    if (a is List) {
      if (!_sameList(a, b as List?)) return false;
    } else if (a is num) {
      if (b is! num || a.toDouble() != b.toDouble()) return false;
    } else if (a != b) {
      return false;
    }
  }
  return true;
}
