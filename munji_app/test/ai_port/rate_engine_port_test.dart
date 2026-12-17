import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/ai/beat_match.dart' as bm;
import 'package:munji_app/ai/p_wave.dart' as pw;
import 'package:munji_app/ai/qrs_detect.dart' as qd;
import 'package:munji_app/ai/rate_engine.dart' as re;
import 'package:munji_app/ai/rate_rules.dart';

/// The rate engine's port (lib/ai/beat_match.dart, p_wave.dart,
/// qrs_detect.dart and rate_engine.dart) against munji-ai's
/// exports/rate_engine_golden.json (7-6.0) and exports/rate_engine_probe.json
/// (7-6a.0), read where they are, never copied here:
///
///   flutter test test/ai_port/rate_engine_port_test.dart
///
/// MUNJI_RE_GOLDEN  the golden file (default: munji-ai beside this
///                  repository's folder)
/// MUNJI_RE_PROBE   the probe file (default: munji-ai beside this
///                  repository's folder)
///
/// Each window is analyse(signal[end - 10000:end], pWave: the case's P wave
/// where the row's p_wave is true, else null), as app_reference.py calls
/// rate_engine.analyse. Every field of the report must be the stored one,
/// floats exactly (null is NaN): they come from integer peaks and the signal
/// through Python's own operations. The detector's decisions (its trace)
/// are counted on each window and must be the probe file's counts for it:
/// the integration's sums go through BLAS in numpy, in an order that is not
/// known, so integ cannot match bit for bit and the decisions are checked
/// instead.
///
/// Expected (17 December 2026, written before the first run; the task
/// file's, 7-6a):
///   A. Constants. Every constant the port uses equals the golden's
///      constants block; every derived sample count equals samples_at_fs;
///      sos and zi equal the golden's filter bit for bit; the golden's
///      switches are as this port assumes.
///   B. Golden. 1,783 of 1,783 windows the same in every field.
///   C. Probe. 264 of 264 windows the same in every field.
///   D. Trace. 2,047 of 2,047 windows with the same counts. Totals:
///      golden: accepted: normal 94,010; threshold 132,194; memory: added
///      88,533; relearn: undone 1,334; P wave 0;
///      probe: P wave 3,070; search-back: P wave 1,853; relearn: P wave
///      12,307; accepted: relearn 18.
///   E. Coverage. 20 of 20 reachable decisions come out of Dart's traces,
///      and no other name.
///   F. Refusals. PWave.fromJson refuses 4 of 4 (another version, p one
///      sample short, fs 500, qrs all NaN) and gives back the stored P wave
///      (toJson); isP is false with no P wave and at r = 2.
///   G. No regression. flutter test test/ai_port on main before this change:
///      115 passed, 1 skipped. After: the same, plus this test;
///      decision_port_test.dart passes as before; flutter analyze: no new
///      issue (main has 1, valid_regexps in lib/services/input_rules.dart).
///
/// Result (17 December 2026, the Mac, flutter test; the first run): A to G
/// as expected.
///   A. All equal; sos and zi bit for bit; the switches as assumed.
///   B. 1,783 of 1,783 windows the same in every field.
///   C. 264 of 264 windows the same in every field.
///   D. 2,047 of 2,047 windows with the same counts; the totals as expected
///      (golden: accepted: normal 94,010, threshold 132,194, memory: added
///      88,533, relearn: undone 1,334, P wave 0; probe: P wave 3,070,
///      search-back: P wave 1,853, relearn: P wave 12,307, accepted: relearn
///      18).
///   E. 20 of 20 decisions, no other name.
///   F. 4 of 4 refused; isP false with no P wave and at r = 2.
///   G. test/ai_port: 121 passed, 1 skipped (115 and 1 on main, plus this
///      file's 6); decision_port_test.dart 27 passed; flutter analyze: the
///      1 issue main has, no new one.
///   Time: 2,047 windows in 1.70 s, 0.83 ms a window (with the trace
///   counted; 0.91 ms in the whole test/ai_port run).
///   Two changes planted after the run, then taken back, showed the checks
///   bite: search-back's stall rule at 0.25 of threshold 2 instead of 0.2
///   (D: 2,027 of 2,047, the fields all the same) and every QRS width one
///   sample longer (B: 0 of 1,783, C: 61 of 264, largest difference 4.0).
void main() {
  final env = Platform.environment;
  final goldenFile = File(
    env['MUNJI_RE_GOLDEN'] ??
        '../../../munji-ai/exports/rate_engine_golden.json',
  );
  final probeFile = File(
    env['MUNJI_RE_PROBE'] ?? '../../../munji-ai/exports/rate_engine_probe.json',
  );

  if (!goldenFile.existsSync()) {
    test(
      'rate engine golden',
      () {},
      skip: 'no golden file at ${goldenFile.path} (set MUNJI_RE_GOLDEN)',
    );
    return;
  }
  final golden =
      jsonDecode(goldenFile.readAsStringSync()) as Map<String, dynamic>;
  final probe = probeFile.existsSync()
      ? jsonDecode(probeFile.readAsStringSync()) as Map<String, dynamic>
      : null;
  final noProbe = probe == null
      ? 'no probe file at ${probeFile.path} (set MUNJI_RE_PROBE)'
      : null;
  final window = golden['window_samples'] as int;

  test('A. constants, sample counts, filter and switches', () {
    final problems = <String>[];
    final k = golden['constants'] as Map<String, dynamic>;

    // Each block's every name: compared with the port's, or not used by it
    // (and why). A name the golden has and this list has not fails.
    void block(
      String name,
      Map<String, Object?> ported,
      Map<String, String> notUsed, {
      Map<String, Object?> mustBe = const {},
    }) {
      final b = k[name] as Map<String, dynamic>;
      for (final key in b.keys) {
        final want = (b[key] as Map<String, dynamic>)['value'];
        if (ported.containsKey(key)) {
          if (!jsonSame(want, ported[key])) {
            problems.add('$name.$key: golden $want, port ${ported[key]}');
          }
        } else if (mustBe.containsKey(key)) {
          if (!jsonSame(want, mustBe[key])) {
            problems.add(
              '$name.$key is $want in munji-ai, ${mustBe[key]} here: '
              'port it first',
            );
          }
        } else if (!notUsed.containsKey(key)) {
          problems.add('$name.$key: in the golden, unknown to the port');
        }
      }
      for (final key in [...ported.keys, ...mustBe.keys]) {
        if (!b.containsKey(key)) problems.add('$name.$key: not in the golden');
      }
    }

    block(
      'detector',
      {
        'BAND_HZ': qd.bandHz,
        'INTEGRATION_MS': qd.integrationMs,
        'REFRACTORY_MS': qd.refractoryMs,
        'T_WAVE_MS': qd.tWaveMs,
        'SEARCHBACK_RR': qd.searchbackRr,
        'SEARCHBACK_SEC': qd.searchbackSec,
        'STALL_SEC': qd.stallSec,
        'LEARN_SEC': qd.learnSec,
        'LOCATE_MS': qd.locateMs,
        'AMP_HALF_MS': qd.ampHalfMs,
        'AMP_RECOVER_FRACTION': qd.ampRecoverFraction,
        'AMP_MEMORY_RANGE': qd.ampMemoryRange,
        'RR_MEMORY_RANGE': qd.rrMemoryRange,
        'MEMORY_LEN': qd.memoryLen,
        'min_amp_mv': qd.qrsMinAmpMv,
      },
      {
        'T_SLOPE': 'T_WAVE_CHECK is off',
        'MEMORY_MIN_BEATS': 'MEMORY_TRUST is off',
        'MEMORY_MIN_SEC': 'MEMORY_TRUST is off',
        'MEMORY_AGE_SEC': 'MEMORY_CARRY is off',
        'QRS_MUST_COUNT_MV': 'ref_amp_mv and MUST_COUNT: not in the app call',
      },
    );
    block(
      'rate_engine',
      {
        'ABSENCE_MAX_PTP_MV': re.absenceMaxPtpMv,
        'ASYSTOLE_CRITICAL_SEC': asystoleCriticalSec,
        'GAP_TRIM_AFTER_SEC': re.gapTrimAfterSec,
        'GAP_TRIM_BEFORE_SEC': re.gapTrimBeforeSec,
        'HR_BRADY': hrBrady,
        'HR_TACHY': hrTachy,
        'NARROW_QRS_MS': re.narrowQrsMs,
        'NOTIFY_BRADY_EMERGENT_BPM': notifyBradyEmergentBpm,
        'NOTIFY_BRADY_URGENT_BPM': notifyBradyUrgentBpm,
        'NOTIFY_SUSTAIN_SEC': notifySustainSec,
        'NOTIFY_TACHY_URGENT_BPM': notifyTachyUrgentBpm,
        'PAUSE_WARNING_SEC': pauseWarningSec,
        'QRS_MIN_AMP_MV': qd.qrsMinAmpMv,
        'QRS_SEARCH_HALF_MS': re.qrsSearchHalfMs,
        'RATE_RUN_BEATS': rateRunBeats,
        'RATE_RUN_TRIM': rateRunTrim,
        'TARGET_FS': targetFs,
        'MIN_DYNAMIC_RANGE': re.minDynamicRange,
      },
      {
        'FAST_NARROW_BPM': 'FAST_NARROW_LABEL is off',
        'QRS_AMP_HALF_MS': 'qrs_amplitudes_mv, not used by analyse',
        'RULES_STRIDE_SEC': 'carry_at, with a carried memory only',
        'RULES_WINDOW_SEC': "the window is the caller's (window_samples)",
      },
      mustBe: {'FAST_NARROW_LABEL': false, 'QRS_UNCERTAIN_MS': null},
    );
    block('p_wave', {
      'P_HALF_SEC': pw.pHalfSec,
      'P_VERSION': pw.pVersion,
      'PRE_SEC': bm.preSec,
      'POST_SEC': bm.postSec,
      'LAG_SEC': bm.lagSec,
      'ALIKE_C': bm.alikeC,
      'SIZE_FACTOR': bm.sizeFactor,
    }, {});

    // The derived sample counts at 250 samples/s.
    final s = bm.sizes(targetFs);
    final counts = <String, int>{
      'refractory': qd.refractoryN,
      'locate': qd.locateN,
      'amp_half': qd.ampHalfN,
      'learn': qd.learnN,
      'stall': qd.stallN,
      't_wave': qd.tWaveN,
      'shortest_x': qd.shortestN,
      'width_half': re.widthHalfN,
      'width_bridge': re.widthBridgeN,
      'gap_trim_after': re.gapTrimAfterN,
      'gap_trim_before': re.gapTrimBeforeN,
      'qrs_pre': s.pre,
      'qrs_len': s.len,
      'lag': s.lag,
      'p_len': pw.pLen(targetFs),
    };
    const countsNotUsed = {
      'slope_win': 'T_WAVE_CHECK is off',
      'memory_age': 'MEMORY_CARRY is off',
      'rate_amp_half': 'qrs_amplitudes_mv, not used by analyse',
    };
    final samples = k['samples_at_fs'] as Map<String, dynamic>;
    for (final key in samples.keys) {
      final want = (samples[key] as Map<String, dynamic>)['value'];
      if (counts.containsKey(key)) {
        if (want != counts[key]) {
          problems.add('samples_at_fs.$key: golden $want, port ${counts[key]}');
        }
      } else if (!countsNotUsed.containsKey(key)) {
        problems.add('samples_at_fs.$key: in the golden, unknown to the port');
      }
    }
    for (final key in counts.keys) {
      if (!samples.containsKey(key)) {
        problems.add('samples_at_fs.$key: not in the golden');
      }
    }

    // The filter, bit for bit.
    final f = golden['filter'] as Map<String, dynamic>;
    if (!sameBits(f['sos'], qd.sos)) problems.add('filter.sos differs');
    if (!sameBits(f['zi'], qd.zi)) problems.add('filter.zi differs');
    final ff = f['filtfilt'] as Map<String, dynamic>;
    if (ff['padtype'] != 'odd') {
      problems.add('filtfilt padtype ${ff['padtype']}');
    }
    if (ff['padlen'] != qd.padLen) {
      problems.add(
        'filtfilt padlen: golden ${ff['padlen']}, port ${qd.padLen}',
      );
    }
    if (f['integration_samples'] != qd.integrationN) {
      problems.add(
        'integration_samples: golden ${f['integration_samples']}, port '
        '${qd.integrationN}',
      );
    }

    // The switches: as this port assumes them.
    final sw = golden['switches'] as Map<String, dynamic>;
    if (!jsonSame(sw, qd.switches)) {
      problems.add(
        'a switch changed in munji-ai: port it first (golden $sw, port '
        '${qd.switches})',
      );
    }

    if (probe != null) {
      for (final key in ['switches', 'filter', 'constants']) {
        if (!jsonSame(probe[key], golden[key])) {
          problems.add('the probe file\'s $key are not the golden\'s');
        }
      }
    }

    say(
      'A. constants: ${problems.isEmpty ? 'all equal' : problems.join('; ')}',
    );
    expect(problems, isEmpty);
  });

  group('windows', () {
    final golds = <Run>[];
    final probes = <Run>[];
    var micros = 0;

    setUpAll(() {
      final gt = probe?['golden_trace'] as Map<String, dynamic>?;
      for (final c in (golden['cases'] as List).cast<Map<String, dynamic>>()) {
        final traces = gt?[c['name']] as List?;
        micros += runCase(c, window, golds, traces);
      }
      if (probe != null) {
        for (final c in (probe['cases'] as List).cast<Map<String, dynamic>>()) {
          micros += runCase(c, window, probes, null);
        }
      }
      final n = golds.length + probes.length;
      say(
        'time: $n windows in ${(micros / 1e6).toStringAsFixed(2)} s, '
        '${(micros / 1e3 / n).toStringAsFixed(2)} ms a window (the trace '
        'counted)',
      );
    });

    test('B. golden: every field of every window', () {
      final same = report('B. golden', golds);
      expect(golds.length, 1783);
      expect(same, golds.length);
    });

    test('C. probe: every field of every window', () {
      final same = report('C. probe', probes);
      expect(probes.length, 264);
      expect(same, probes.length);
    }, skip: noProbe);

    test('D. trace: the decisions of every window', () {
      final all = [...golds, ...probes];
      final same = all.where((r) => mapSame(r.trace, r.wantTrace)).length;
      say('D. trace: $same of ${all.length} windows with the same counts');
      final bad = all.where((r) => !mapSame(r.trace, r.wantTrace));
      if (bad.isNotEmpty) {
        final r = bad.first;
        say(
          '   first that differs: ${r.caseName} end ${r.end}: golden '
          '${r.wantTrace}, port ${r.trace}',
        );
      }
      final gTot = totals(golds), pTot = totals(probes);
      say('   golden totals: $gTot');
      say('   probe totals: $pTot');
      expect(all.length, 2047);
      expect(same, all.length);
      expect(gTot['accepted: normal'], 94010);
      expect(gTot['threshold'], 132194);
      expect(gTot['memory: added'], 88533);
      expect(gTot['relearn: undone'], 1334);
      expect(gTot['P wave'] ?? 0, 0);
      expect(pTot['P wave'], 3070);
      expect(pTot['search-back: P wave'], 1853);
      expect(pTot['relearn: P wave'], 12307);
      expect(pTot['accepted: relearn'], 18);
    }, skip: noProbe);

    test('E. coverage: every reachable decision, and no other', () {
      final reachable = (probe!['reachable'] as List).cast<String>().toSet();
      final seen = {
        for (final r in [...golds, ...probes]) ...r.trace.keys,
      };
      final missing = reachable.difference(seen);
      final other = seen.difference(reachable);
      say(
        'E. coverage: ${reachable.length - missing.length} of '
        '${reachable.length} decisions; missing $missing; other $other',
      );
      expect(reachable.length, 20);
      expect(missing, isEmpty);
      expect(other, isEmpty);
    }, skip: noProbe);
  });

  test('F. the P wave read back, and isP at the edges', () {
    final c = (golden['cases'] as List).cast<Map<String, dynamic>>().firstWhere(
      (c) => c['p_wave'] != null,
    );
    final stored = c['p_wave'] as Map<String, dynamic>;
    final p = pw.PWave.fromJson(stored);
    expect(jsonSame(p.toJson(), stored), isTrue, reason: 'toJson');

    // A copy of the stored P wave (its lists copied too), changed by [how].
    Map<String, dynamic> changed(void Function(Map<String, dynamic>) how) {
      final d = <String, dynamic>{
        for (final MapEntry(:key, :value) in stored.entries)
          key: value is List ? List<Object?>.of(value) : value,
      };
      how(d);
      return d;
    }

    final bad = {
      'another version': changed((d) => d['version'] = 2),
      'p one sample short': changed((d) => (d['p'] as List).removeLast()),
      'fs 500': changed((d) => d['fs'] = 500),
      'qrs all NaN': changed(
        (d) => d['qrs'] = List<double>.filled(
          (d['qrs'] as List).length,
          double.nan,
        ),
      ),
    };
    var refused = 0;
    for (final MapEntry(:key, :value) in bad.entries) {
      try {
        pw.PWave.fromJson(value);
        say('   not refused: $key');
      } on FormatException {
        refused++;
      }
    }
    final x = signalOf(c).sublist(0, window);
    final noP = pw.isP(x, 1000, null);
    final atTwo = pw.isP(x, 2, p);
    say(
      'F. refusals: $refused of ${bad.length}; isP with no P wave $noP, at '
      'r = 2 $atTwo',
    );
    expect(refused, bad.length);
    expect(noP, isFalse);
    expect(atTwo, isFalse);
  });
}

// ------------------------------------------------------------------ helpers

void say(String s) {
  // ignore: avoid_print
  print(s);
}

/// One window: what it was, what differed, and the decisions.
class Run {
  Run(
    this.caseName,
    this.end,
    this.diffs,
    this.maxFloatDiff,
    this.trace,
    this.wantTrace,
  );
  final String caseName;
  final int end;
  final List<String> diffs;
  final double maxFloatDiff;
  final Map<String, int> trace;
  final Map<String, dynamic>? wantTrace;
}

/// Every window of one case, into [out]; the microseconds analyse took.
int runCase(Map<String, dynamic> c, int window, List<Run> out, List? traces) {
  final name = c['name'] as String;
  final signal = signalOf(c);
  expect(signal.length, c['samples'], reason: '$name: samples');
  final pWave = c['p_wave'] == null
      ? null
      : pw.PWave.fromJson(c['p_wave'] as Map<String, dynamic>);
  final rows = (c['windows'] as List).cast<Map<String, dynamic>>();
  var micros = 0;
  final sw = Stopwatch();
  for (var i = 0; i < rows.length; i++) {
    final row = rows[i];
    final end = row['end'] as int;
    final usesP = row['p_wave'] as bool;
    if (usesP && pWave == null) fail('$name end $end: p_wave and no P wave');
    final x = Float64List.sublistView(signal, end - window, end);
    final counts = <String, int>{};
    sw
      ..reset()
      ..start();
    final rep = re.analyse(
      x,
      pWave: usesP ? pWave : null,
      trace: (what) => counts[what] = (counts[what] ?? 0) + 1,
    );
    sw.stop();
    micros += sw.elapsedMicroseconds;
    final floatDiffs = <double>[];
    final diffs = compareRow(row, rep, floatDiffs);
    final want = traces != null
        ? traces[i] as Map<String, dynamic>
        : row['trace'] as Map<String, dynamic>?;
    out.add(
      Run(
        name,
        end,
        diffs,
        floatDiffs.fold(0.0, (a, b) => b > a ? b : a),
        counts,
        want,
      ),
    );
  }
  return micros;
}

/// What differs between a stored row and the port's report: "field: golden
/// ..., port ...", in the row's order; each float difference into
/// [floatDiffs] (infinity when one of the two is null).
List<String> compareRow(
  Map<String, dynamic> row,
  RateReport r,
  List<double> floatDiffs,
) {
  final out = <String>[];
  void float(String field, double got) {
    final want = row[field];
    if (!sameFloat(want, got)) {
      out.add('$field: golden $want, port $got');
      floatDiffs.add(
        want == null || got.isNaN
            ? double.infinity
            : ((want as num).toDouble() - got).abs(),
      );
    }
  }

  void exact(String field, Object? got) {
    if (!jsonSame(row[field], got)) {
      out.add('$field: golden ${row[field]}, port $got');
    }
  }

  exact('peaks', r.peaks);
  exact('n_rejected', r.nRejected);
  exact('n_beats', r.nBeats);
  exact('flat', r.flat);
  float('longest_gap_sec', r.longestGapSec);
  float('unreadable_gap_sec', r.unreadableGapSec);
  final g = r.gapAt;
  exact('gap_at', g == null ? <int>[] : [g.$1, g.$2]);
  float('bpm', r.bpm);
  float('slow_run_bpm', r.slowRunBpm);
  float('fast_run_bpm', r.fastRunBpm);
  float('slow_sustained_bpm', r.slowSustainedBpm);
  float('fast_sustained_bpm', r.fastSustainedBpm);
  float('qrs_ms', r.qrsMs);
  exact('qrs_class', r.qrsClass);
  final want = (row['findings'] as List).cast<List>();
  var same = want.length == r.findings.length;
  for (var i = 0; same && i < want.length; i++) {
    final w = want[i], f = r.findings[i];
    same =
        w[0] == f.kind &&
        w[1] == f.severity &&
        sameFloat(w[2], f.value) &&
        w[3] == f.detail;
    if (!same && w[0] == f.kind && !sameFloat(w[2], f.value)) {
      floatDiffs.add(
        w[2] == null || f.value.isNaN
            ? double.infinity
            : ((w[2] as num).toDouble() - f.value).abs(),
      );
    }
  }
  if (!same) {
    out.add(
      'findings: golden $want, port '
      '${[
        for (final f in r.findings) [f.kind, f.severity, f.value, f.detail],
      ]}',
    );
  }
  return out;
}

/// B and C's lines; how many windows are the same in every field.
int report(String what, List<Run> runs) {
  final same = runs.where((r) => r.diffs.isEmpty).length;
  say('$what: $same of ${runs.length} windows the same in every field');
  final bad = runs.where((r) => r.diffs.isNotEmpty);
  if (bad.isNotEmpty) {
    final r = bad.first;
    say('   first that differs: ${r.caseName} end ${r.end}: ${r.diffs.first}');
    final largest = runs.fold(
      0.0,
      (a, r) => r.maxFloatDiff > a ? r.maxFloatDiff : a,
    );
    if (largest > 0) say('   largest float difference: $largest');
  }
  return same;
}

Map<String, int> totals(List<Run> runs) {
  final out = <String, int>{};
  for (final r in runs) {
    r.trace.forEach((k, v) => out[k] = (out[k] ?? 0) + v);
  }
  return Map.fromEntries(
    out.entries.toList()..sort((a, b) => a.key.compareTo(b.key)),
  );
}

/// A case's signal: float64, little-endian, base64.
Float64List signalOf(Map<String, dynamic> c) {
  final bytes = base64Decode(c['signal_b64'] as String);
  final data = ByteData.sublistView(bytes);
  return Float64List.fromList([
    for (var i = 0; i < bytes.length ~/ 8; i++)
      data.getFloat64(8 * i, Endian.little),
  ]);
}

/// A stored float (null for NaN) and the port's, exactly.
bool sameFloat(Object? want, double got) =>
    want == null ? got.isNaN : (want as num).toDouble() == got;

/// Two JSON-like values the same: numbers by value (null and NaN the same),
/// lists in order, maps by key.
bool jsonSame(Object? a, Object? b) {
  if (a is num && b is num) {
    return a == b || (a is double && b is double && a.isNaN && b.isNaN);
  }
  if (a == null || b == null) {
    return (a == null || (a is double && a.isNaN)) &&
        (b == null || (b is double && b.isNaN));
  }
  if (a is List && b is List) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!jsonSame(a[i], b[i])) return false;
    }
    return true;
  }
  if (a is Map && b is Map) {
    if (a.length != b.length) return false;
    for (final k in a.keys) {
      if (!b.containsKey(k) || !jsonSame(a[k], b[k])) return false;
    }
    return true;
  }
  return a == b;
}

/// The port's counts and the stored ones (no stored counts: never the same).
bool mapSame(Map<String, int> got, Map<String, dynamic>? want) =>
    want != null && jsonSame(got, want);

/// Two nested lists of doubles with the same bits.
bool sameBits(Object? a, Object? b) {
  if (a is List && b is List) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!sameBits(a[i], b[i])) return false;
    }
    return true;
  }
  if (a is num && b is num) {
    final x = ByteData(8)..setFloat64(0, a.toDouble());
    final y = ByteData(8)..setFloat64(0, b.toDouble());
    return x.getUint64(0) == y.getUint64(0);
  }
  return false;
}
