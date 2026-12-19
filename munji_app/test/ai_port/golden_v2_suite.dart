import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart' hide test;
import 'package:munji_app/ai/ai_calls.dart';
import 'package:munji_app/ai/ai_input.dart';
import 'package:munji_app/ai/ai_signal.dart';
import 'package:munji_app/ai/beat_segmenter.dart';
import 'package:munji_app/ai/beat_windows.dart';
import 'package:munji_app/ai/decision_layer.dart';
import 'package:munji_app/ai/packet_stream.dart';
import 'package:munji_app/ai/quality_gate.dart';
import 'package:munji_app/ai/rhythm_net.dart';
import 'package:munji_app/ai/shockable_net.dart';
import 'package:munji_app/ai/template_comparator.dart';
import 'package:munji_app/ai/vfvt_namer.dart';
import 'package:munji_app/ai/wide_baseline.dart';
import 'package:munji_app/services/device_config.dart';

import 'calls_check.dart';
import 'comparator_check.dart';
import 'golden_test_timeout.dart';
import 'patch_on_check.dart';

// The tests against munji-ai's golden file version 2, moved here from
// app_golden_v2_port_test.dart (what it runs is described there) so the
// computer's test and the phone's (integration_test/device_golden_test.dart)
// run the same code. Only where the files are differs: GoldenV2Files.

/// The files the version 2 suite reads and the ones it writes.
class GoldenV2Files {
  GoldenV2Files({
    required this.golden,
    required this.out,
    required this.eventsOut,
    required this.only,
  });

  /// On the computer: the environment variables
  /// app_golden_v2_port_test.dart lists, with the same defaults.
  factory GoldenV2Files.fromEnvironment(Map<String, String> env) =>
      GoldenV2Files(
        golden: File(
          env['MUNJI_GOLDEN_V2'] ??
              '../../../munji-ai/exports/app_reference_golden_v2.json',
        ),
        out: File(env['MUNJI_PORT_OUT'] ?? 'build/ai_port/port_v2.json'),
        eventsOut: env['MUNJI_EVENTS_OUT'],
        only: (env['MUNJI_CASES'] ?? '')
            .split(',')
            .map((s) => s.trim())
            .where((s) => s.isNotEmpty)
            .toSet(),
      );

  /// On the phone: the golden file in [dir] under its exports/ name,
  /// port_v2.json written there too; every case, no events file.
  factory GoldenV2Files.inDirectory(String dir) => GoldenV2Files(
    golden: File('$dir/app_reference_golden_v2.json'),
    out: File('$dir/port_v2.json'),
    eventsOut: null,
    only: const {},
  );

  final File golden;

  /// Where port_v2.json goes.
  final File out;

  /// Where each case's events go (MUNJI_EVENTS_OUT); not written when null.
  final String? eventsOut;

  /// Case names to run; every case when empty.
  final Set<String> only;
}

/// Every test of app_golden_v2_port_test.dart, on [files].
void goldenV2Tests(GoldenV2Files files) {
  final goldenFile = files.golden;
  final outFile = files.out;
  final eventsPath = files.eventsOut;
  // A port_v2.json from an earlier run must never be checked as this run's:
  // removed first, so a run that skips or fails early leaves none.
  if (outFile.existsSync()) outFile.deleteSync();
  final only = files.only;

  _bleStreamChecks();
  _leadOffCheck();

  if (!goldenFile.existsSync()) {
    test(
      'app golden version 2',
      () {},
      skip: 'no golden file at ${goldenFile.path} (set MUNJI_GOLDEN_V2)',
    );
    return;
  }

  final golden =
      jsonDecode(goldenFile.readAsStringSync()) as Map<String, dynamic>;
  final every = golden['filter_every'] as int;
  final tolerance = ((golden['tolerances'] as Map)['decoded_mv'] as num)
      .toDouble();
  final cases = (golden['cases'] as List)
      .cast<Map<String, dynamic>>()
      .where((c) => only.isEmpty || only.contains(c['name']))
      .toList();

  // case name -> {stage: answer}, written once every case has run
  final port = <String, Map<String, dynamic>>{};
  final fed = <String, List<List<Object>>>{};

  // the models from the app's assets, each input counted and checked
  late QualityGate gate;
  late BeatSegmenter beat;
  late ShockableNet shockable;
  late RhythmNet rhythm;
  late VfvtNamer namer;
  late WideBaseline wideBaseline;
  late TemplateComparator comparator;
  var inputs = 0;
  var notFinite = 0;
  var comparatorInputs = 0;
  var comparatorMaxDp = 0.0;
  // 8-5: the rate rows' usable left out near the line, and the largest
  // |mean - the golden's|
  var rateExempt = 0;
  var rateMaxMean = 0.0;
  void seen(List<double> x) {
    inputs++;
    if (x.any((v) => !v.isFinite)) notFinite++;
  }

  late final AiModels models = (
    gate: (f) {
      seen(f);
      return gate.run(f);
    },
    beat: (w) {
      seen(w);
      return beat.run(w);
    },
    shockable: (w) {
      seen(w);
      return shockable.run(w);
    },
    rhythm: (w) {
      seen(w);
      return rhythm.run(w);
    },
    pVt: (z) {
      seen(z);
      return namer.pVt(z);
    },
    wide: (t) {
      seen(t);
      return wideBaseline.run(t);
    },
    comparator: (x) {
      seen(x);
      comparatorInputs++;
      return comparator.run(x);
    },
  );
  setUpAll(() async {
    gate = await QualityGate.fromAsset();
    beat = await BeatSegmenter.fromAsset();
    shockable = await ShockableNet.fromAsset();
    rhythm = await RhythmNet.fromAsset();
    namer = await VfvtNamer.fromAsset();
    wideBaseline = await WideBaseline.fromAsset();
    comparator = await TemplateComparator.fromAsset();
  });
  tearDownAll(() {
    gate.close();
    beat.close();
    shockable.close();
    rhythm.close();
    wideBaseline.close();
    comparator.close();
  });

  tearDownAll(() {
    outFile.parent.createSync(recursive: true);
    outFile.writeAsStringSync(jsonEncode(_jsonReady({'cases': port})));
    // ignore: avoid_print
    print(
      'wrote ${outFile.path}: ${port.length} of '
      '${(golden['cases'] as List).length} cases',
    );
    if (eventsPath != null) {
      File(eventsPath)
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(jsonEncode(fed));
      // ignore: avoid_print
      print('wrote $eventsPath: the events of ${fed.length} cases');
    }
  });

  test('every case asked for is in the golden file', () {
    final names = cases.map((c) => c['name']).toSet();
    expect(only.difference(names), isEmpty);
  });

  for (final c in cases) {
    final name = c['name'] as String;

    test(name, () {
      final input = c['input'] as Map<String, dynamic>;
      final events = _eventList(
        base64.decode(input['packets_b64'] as String),
        input['arrivals'] as List,
        input['events'] as List,
      );
      final inputsBefore = inputs, notFiniteBefore = notFinite;
      final calls = AiCalls();
      final sig = AiSignal(models, calls: calls);
      final tl = sig.timeline;
      var refused = 0;
      for (final e in events) {
        switch (e.kind) {
          case 'packet':
            try {
              tl.packet(e.value as Uint8List, e.t);
            } on ArgumentError {
              refused++;
            }
          case 'lead':
            tl.lead(e.value as int, e.t);
          case 'status':
            tl.status(e.value as int, e.t);
          case 'connected':
            tl.connected(e.t);
          case 'disconnected':
            tl.disconnected(e.t);
          case 'clock':
            tl.clock(e.t);
          default:
            fail('event ${e.kind}');
        }
      }
      sig.finish(); // the end of the wear, as run_events
      if (eventsPath != null) {
        fed[name] = [
          for (final e in events) [e.t, e.kind],
        ];
      }

      final n = tl.samples;
      final raw = tl.raw;
      final flags = tl.flags;
      final gaps = [
        for (final g in tl.gaps) [g.first, g.end, g.cause.name],
      ];
      final stream = Map<String, int>.of(tl.stream.counts);
      final xf = sig.filtered;
      port[name] = {
        'decoded': {
          'samples': n,
          'mv': [for (var i = 0; i < n; i += every) raw[i]],
          'gaps': gaps,
          'measurements': tl.measurements,
          'stream': stream,
        },
        'filter': [for (var i = 0; i < xf.length; i += every) xf[i]],
        'gate': [
          for (final r in sig.gateRows) [r.start, r.p],
        ],
        'beat': [
          for (final r in sig.beatRows)
            {
              't': r.t,
              'usable': r.usable,
              'beats': [
                for (final (at, c) in r.beats) [at, c],
              ],
              if (r.noData != null) 'no_data': r.noData!.name,
              'mean': r.mean,
              'margin': r.margin,
            },
        ],
        'shockable': [
          for (final r in sig.shockRows)
            {
              't': r.t,
              'p': r.p,
              'p_vt': r.pVt,
              'usable': r.usable,
              'lead_off': r.leadOff,
              if (r.noData != null) 'no_data': r.noData!.name,
              'mean': r.mean,
            },
        ],
        'rhythm': [
          for (final r in sig.rhythmRows)
            {
              't': r.t,
              'p': r.p == null ? [null, null, null] : [...r.p!],
              'usable': r.usable,
              'lead_off': r.leadOff,
              if (r.noData != null) 'no_data': r.noData!.name,
              'mean': r.mean,
            },
        ],
        // 7-4: each measurement's, in order (tracker_template: 7-7b)
        'patch_on': [
          for (final p in [...sig.patchOns, sig.patchOn]) p.toJson(),
        ],
        // 7-5
        'comparator': [for (final r in sig.comparatorRows) comparatorJson(r)],
        // 7-7b: the SVT tracker's alert and report events
        'fast_narrow': [
          for (final r in sig.fastNarrowRows)
            {
              't': r.t,
              'kind': r.kind,
              'usable': r.usable,
              'lead_off': r.leadOff,
            },
        ],
        // 8-5: the rate rows, and the decision layer's calls, alerts (with
        // the app's time, at), recording requests and report
        'rate': rateRows(sig.rateRows),
        'calls': callRows(calls.calls),
        'alerts': callAlertRows(calls),
        'recordings': recordingRows(calls.recordings),
        'report': calls.report(),
      };

      final expected = (c['expected'] as Map)['decoded'] as Map;
      // 1. the app's parser refused no notification
      expect(refused, 0, reason: 'notifications refused');
      // 2. the timeline is the packets' samples and the missing ones, and
      //    the missing ones are the packets the stream counted lost (the
      //    stream's count is its own, not taken from the timeline)
      final missingSamples = tl.gaps.fold<int>(
        0,
        (s, g) => s + g.end - g.first,
      );
      expect(
        n,
        stream['packets']! * DeviceConfig.samplesPerPacket + missingSamples,
        reason: 'samples: packets x 8 + missing',
      );
      expect(
        stream['lost_packets']! * DeviceConfig.samplesPerPacket,
        missingSamples,
        reason: 'lost packets x 8 against the missing samples',
      );
      // 3. a missing sample, and only one, is NaN, flagged with its gap's
      //    cause; every other sample is finite and flagged -1, 0 or 1
      var g = 0;
      for (var i = 0; i < n; i++) {
        while (g < tl.gaps.length && tl.gaps[g].end <= i) {
          g++;
        }
        final inGap = g < tl.gaps.length && tl.gaps[g].first <= i;
        if (inGap) {
          expect(raw[i].isNaN, isTrue, reason: 'sample $i: missing, not NaN');
          expect(flags[i], tl.gaps[g].cause.code, reason: 'sample $i: flag');
        } else {
          expect(raw[i].isFinite, isTrue, reason: 'sample $i: not finite');
          expect(flags[i], inInclusiveRange(-1, 1), reason: 'sample $i: flag');
        }
      }
      // 4. measurements from 0, in order, each where a gap ends
      final m = tl.measurements;
      expect(m.first, 0, reason: 'the first measurement');
      for (var k = 1; k < m.length; k++) {
        expect(m[k] > m[k - 1], isTrue, reason: 'measurements in order');
        expect(
          tl.gaps.any((x) => x.end == m[k]),
          isTrue,
          reason: 'measurement $k at ${m[k]}: not where a gap ends',
        );
      }
      // 5. the golden file's: the timeline's length, its gaps, its
      //    measurements and the stream's counts exactly; every
      //    FILTER_EVERY-th sample within the tolerance, null where missing
      expect(n, expected['samples'], reason: 'samples');
      expect(gaps, expected['gaps'], reason: 'gaps');
      expect(m, expected['measurements'], reason: 'measurements');
      expect(stream, expected['stream'], reason: 'stream');
      final mv = (port[name]!['decoded'] as Map)['mv'] as List<double>;
      final ev = expected['mv'] as List;
      expect(mv.length, ev.length, reason: 'mv values');
      for (var i = 0; i < mv.length; i++) {
        if (ev[i] == null) {
          expect(mv[i].isNaN, isTrue, reason: 'mv $i: expected null');
        } else {
          expect(
            (mv[i] - (ev[i] as num).toDouble()).abs(),
            lessThanOrEqualTo(tolerance),
            reason: 'mv $i: ${mv[i]}, expected ${ev[i]}',
          );
        }
      }

      // 6. one filtered sample for every sample on the timeline (the wear
      //    finished), NaN exactly where a sample is missing
      expect(xf.length, n, reason: 'filtered samples');
      final nanBefore = List<int>.filled(n + 1, 0);
      for (var i = 0; i < n; i++) {
        nanBefore[i + 1] = nanBefore[i] + (raw[i].isNaN ? 1 : 0);
        if (raw[i].isNaN != xf[i].isNaN) {
          fail('filtered sample $i: ${xf[i]}, the sample ${raw[i]}');
        }
      }
      bool hasGap(int s, int e) => nanBefore[e] - nanBefore[s] > 0;
      // 7. one gate row for every whole 5 s block on the grid from sample 0;
      //    p null exactly where the block has a sample missing, else finite
      const qlen = AiSignal.gateSamples;
      final gateRows = sig.gateRows;
      expect(gateRows.length, n ~/ qlen, reason: 'gate rows');
      for (var k = 0; k < gateRows.length; k++) {
        final r = gateRows[k];
        expect(r.start, k * qlen, reason: 'gate row $k: start');
        expect(
          r.p == null,
          hasGap(r.start, r.start + qlen),
          reason: 'gate row $k: p ${r.p}',
        );
        expect(
          r.p == null || r.p!.isFinite,
          isTrue,
          reason: 'gate row $k: p ${r.p}',
        );
      }
      // 8. each window on its grid, every tick up to the last whole one;
      //    no_data exactly where the window has a sample missing, and no
      //    model output there
      final lastTick = n ~/ AiSignal.tick * AiSignal.tick;
      void grid(
        String stage,
        List<(int, int, GapCause?, bool)> rows,
        int len,
        int stride,
      ) {
        expect(
          rows.length,
          lastTick < len ? 0 : (lastTick - len) ~/ stride + 1,
          reason: '$stage rows',
        );
        for (var k = 0; k < rows.length; k++) {
          final (start, end, gap, out) = rows[k];
          expect(start, k * stride, reason: '$stage row $k: start');
          expect(end, start + len, reason: '$stage row $k: end');
          expect(
            gap != null,
            hasGap(start, end),
            reason: '$stage row $k: no_data $gap',
          );
          expect(
            gap != null && out,
            isFalse,
            reason: '$stage row $k: a model output with no_data',
          );
        }
      }

      grid(
        'beat',
        [
          for (final r in sig.beatRows)
            (r.start, r.end, r.noData, r.beats.isNotEmpty || r.margin != null),
        ],
        AiSignal.beatSamples,
        AiSignal.beatStride,
      );
      grid(
        'shockable',
        [
          for (final r in sig.shockRows)
            (r.start, r.end, r.noData, r.p != null || r.pVt != null),
        ],
        AiSignal.shockSamples,
        AiSignal.shockStride,
      );
      grid(
        'rhythm',
        [
          for (final r in sig.rhythmRows)
            (r.start, r.end, r.noData, r.p != null),
        ],
        AiSignal.rhythmSamples,
        AiSignal.rhythmStride,
      );
      for (final r in sig.shockRows) {
        expect(
          r.noData == null,
          r.p != null,
          reason: 'shockable at ${r.t}: p ${r.p}',
        );
        expect(
          r.pVt != null,
          r.p != null && r.p! >= const DecisionConfig().shockThreshold,
          reason: 'shockable at ${r.t}: p ${r.p}, p_vt ${r.pVt}',
        );
      }
      for (final r in sig.rhythmRows) {
        expect(
          r.noData == null,
          r.p != null,
          reason: 'rhythm at ${r.t}: p ${r.p}',
        );
      }
      // 9. check 11 of version 1 with gaps: every mean finite, or null
      //    only where a gate block the window reads has a sample missing;
      //    the beat margin there only when the model ran, and finite then
      bool readsGap(int s, int e) {
        final to = e ~/ qlen < gateRows.length ? e ~/ qlen : gateRows.length;
        for (var b = s ~/ qlen; b < to; b++) {
          if (gateRows[b].p == null) return true;
        }
        return false;
      }

      for (final (stage, s, e, mean) in [
        for (final r in sig.beatRows) ('beat', r.start, r.end, r.mean),
        for (final r in sig.shockRows) ('shockable', r.start, r.end, r.mean),
        for (final r in sig.rhythmRows) ('rhythm', r.start, r.end, r.mean),
      ]) {
        expect(
          mean == null,
          readsGap(s, e),
          reason: '$stage at ${e / 250}: mean $mean',
        );
        expect(
          mean == null || mean.isFinite,
          isTrue,
          reason: '$stage at ${e / 250}: mean $mean',
        );
      }
      for (final r in sig.beatRows) {
        expect(
          r.margin != null,
          r.noData == null && r.usable,
          reason: 'beat at ${r.t}: margin ${r.margin}, usable ${r.usable}',
        );
        expect(
          r.margin == null || r.margin!.isFinite,
          isTrue,
          reason: 'beat at ${r.t}: margin ${r.margin}',
        );
      }
      // 10. no model got a value that is not a number (G6)
      expect(inputs - inputsBefore, greaterThan(0), reason: 'model inputs');
      expect(
        notFinite - notFiniteBefore,
        0,
        reason: 'model inputs with a value that is not a number',
      );
      // 11. patch-on (7-4): each measurement's record the golden file's, in
      //    every key, tracker_template too (7-7b), within munji-ai's check
      final want = (c['expected'] as Map)['patch_on'] as List;
      final got = port[name]!['patch_on'] as List;
      expect(
        goldenClose(want, got, patchOnTolerance),
        isTrue,
        reason: 'patch_on: $got, expected $want',
      );
      // 12. the comparator (7-5): the golden file's rows, t and peaks, p
      //    within 1e-4, unlike, plausible and no_data the same
      final d = comparatorDiffs(
        (c['expected'] as Map)['comparator'] as List,
        port[name]!['comparator'] as List,
      );
      if (d.maxDp > comparatorMaxDp) comparatorMaxDp = d.maxDp;
      expect(d.diffs, isEmpty, reason: 'comparator');
      // 13. the SVT tracker (7-7b): the golden file's fast_narrow rows, t
      //    within its time_s, kind, usable and lead_off the same
      final timeTol = ((golden['tolerances'] as Map)['time_s'] as num)
          .toDouble();
      final wantFn = ((c['expected'] as Map)['fast_narrow'] as List)
          .cast<Map>();
      final gotFn = (port[name]!['fast_narrow'] as List).cast<Map>();
      final fnBad = <String>[
        if (gotFn.length != wantFn.length)
          '${gotFn.length} rows, expected ${wantFn.length}',
        for (var k = 0; k < gotFn.length && k < wantFn.length; k++)
          if (((gotFn[k]['t'] as double) - (wantFn[k]['t'] as num)).abs() >
                  timeTol ||
              gotFn[k]['kind'] != wantFn[k]['kind'] ||
              gotFn[k]['usable'] != wantFn[k]['usable'] ||
              gotFn[k]['lead_off'] != wantFn[k]['lead_off'])
            'row $k: ${gotFn[k]}, expected ${wantFn[k]}',
      ];
      expect(fnBad, isEmpty, reason: 'fast_narrow');
      // 14. the decision layer's calls (8-5), as munji-ai's compare: calls,
      //     recordings and report within its time_s (_close); alerts, t and
      //     at within it, the rest the same; rate, t and mean within it,
      //     the decisions the same, usable left out near the line
      final cd = callsDiffs(
        c['expected'] as Map,
        port[name]!,
        tol: timeTol,
        nearLine: ((golden['tolerances'] as Map)['near_line'] as num)
            .toDouble(),
      );
      rateExempt += cd.exempt;
      if (cd.maxMean > rateMaxMean) rateMaxMean = cd.maxMean;
      expect(cd.diffs, isEmpty, reason: 'the calls stages');
    });
  }

  callsSummary(
    port,
    cases,
    title: 'calls: every case (8-5)',
    table: _callsTable,
    totals: _callsTotals,
    rate: () => (exempt: rateExempt, maxMean: rateMaxMean),
    only: only,
  );

  test('fast_narrow: the rows of every case (7-7b)', () {
    final rows = <String, int>{};
    for (final MapEntry(key: name, value: p) in port.entries) {
      final n = (p['fast_narrow'] as List).length;
      if (n > 0) rows[name] = n;
    }
    // ignore: avoid_print
    print('fast_narrow: ${rows.values.fold(0, (a, b) => a + b)} rows: $rows');
    if (only.isEmpty) {
      expect(rows, {'synthetic/svt': 2, 'synthetic/svt_jitter': 1});
    }
  });

  test('patch_on: the records of every case (7-4, 7-7b)', () {
    var records = 0, found = 0, wide = 0, pWave = 0, tracker = 0;
    for (final p in port.values) {
      for (final r in (p['patch_on'] as List).cast<Map<String, Object?>>()) {
        records++;
        if (r['found'] == true) found++;
        if (r['wide'] == true) wide++;
        if (r['p_wave'] == true) pWave++;
        if (r.containsKey('tracker_template')) tracker++;
      }
    }
    // ignore: avoid_print
    print(
      'patch_on: $records records in ${port.length} cases, found $found, '
      'wide $wide, p_wave $pWave, tracker_template $tracker',
    );
    if (only.isEmpty) {
      expect(port.length, 26, reason: 'cases');
      expect([records, found, wide, pWave, tracker], [31, 28, 3, 26, 28]);
      final f450 = (port['cinc/f450s']!['patch_on'] as List).single as Map;
      expect(f450['stretch'], [10.0, 20.0]);
    }
  });

  test('comparator: the rows of every case (7-5)', () {
    // rows, no_data, beats (each once), unlike, not plausible: limit B of
    // 7-5
    const table = <String, List<int>>{
      'synthetic/clean': [27, 0, 311, 0, 0],
      'synthetic/vf': [27, 0, 391, 141, 0],
      'synthetic/af': [53, 0, 718, 0, 0],
      'synthetic/asystole': [17, 0, 183, 0, 0],
      'synthetic/brady': [29, 0, 263, 0, 0],
      'synthetic/profound': [29, 0, 244, 0, 0],
      'synthetic/svt': [29, 0, 480, 0, 0],
      'synthetic/svt_jitter': [29, 0, 486, 0, 0],
      'synthetic/pvc': [33, 0, 380, 105, 0],
      'synthetic/noise': [23, 0, 263, 61, 7],
      'synthetic/lead_off': [17, 2, 168, 0, 0],
      'synthetic/wct': [23, 0, 322, 128, 0],
      'synthetic/small': [9, 0, 101, 0, 0],
      'gap/packet_lost': [27, 2, 274, 0, 0],
      'gap/link_down': [27, 7, 204, 0, 0],
      'gap/lead_off': [23, 3, 239, 0, 0],
      'gap/lead_off_while_down': [24, 6, 204, 0, 0],
      'gap/restart': [23, 4, 227, 0, 0],
      'gap/charging': [24, 6, 204, 0, 0],
      'cinc/a142s': [0, 0, 0, 0, 0],
      'cinc/b124s': [27, 0, 223, 0, 0],
      'cinc/a103l': [0, 0, 0, 0, 0],
      'fantasia/f1o02': [27, 0, 256, 0, 0],
      'cinc/t106s': [0, 0, 0, 0, 0],
      'cinc/v131l': [27, 0, 331, 0, 0],
      'cinc/f450s': [27, 0, 55, 50, 6],
    };
    final total = [0, 0, 0, 0, 0];
    final causes = <String, int>{};
    var inRows = 0;
    for (final MapEntry(key: name, value: p) in port.entries) {
      final n = comparatorCounts(p['comparator'] as List);
      final noData = n.noData.values.fold(0, (a, b) => a + b);
      final got = [n.rows, noData, n.beats, n.unlike, n.notPlausible];
      // ignore: avoid_print
      print(
        'comparator $name: rows ${n.rows}, no_data ${n.noData}, beats '
        '${n.beats} (${n.inRows} in the rows), unlike ${n.unlike}, '
        'not plausible ${n.notPlausible}',
      );
      if (table.containsKey(name)) expect(got, table[name], reason: name);
      for (var k = 0; k < 5; k++) {
        total[k] += got[k];
      }
      n.noData.forEach((k, v) => causes[k] = (causes[k] ?? 0) + v);
      inRows += n.inRows;
    }
    // ignore: avoid_print
    print(
      'comparator: ${port.length} cases, rows ${total[0]}, no_data '
      '${total[1]} $causes, beats ${total[2]} ($inRows in the rows), '
      'unlike ${total[3]}, not plausible ${total[4]}; largest '
      '|p - golden p| $comparatorMaxDp; inputs $comparatorInputs',
    );
    if (only.isEmpty) {
      expect(port.length, 26, reason: 'cases');
      expect(total, [601, 30, 6527, 485, 13], reason: 'the totals');
      expect(causes, {'bluetooth': 16, 'patch': 8, 'intended': 6});
      expect(inRows, 10936, reason: 'beats in the rows');
      expect(comparatorInputs, greaterThan(0), reason: 'comparator inputs');
    }
  });
}

/// 8-5 A: each case's calls, alerts (kind, t, at) and recording requests,
/// written before the first run (the golden file of munji-ai 4da96f1).
/// Result (19 December 2026): every case as here, and the totals.
const _callsTable = <String, CallsExpected>{
  'synthetic/clean': (calls: 332, alerts: [], recordings: 0),
  'synthetic/vf': (
    calls: 332,
    alerts: [('VF/VT', 132.5, 136.5)],
    recordings: 1,
  ),
  'synthetic/af': (
    calls: 635,
    alerts: [('AF/AFL', 180.0, 184.0)],
    recordings: 0,
  ),
  'synthetic/asystole': (
    calls: 215,
    alerts: [('pause', 125.0, 129.0), ('asystole', 127.5, 131.5)],
    recordings: 1,
  ),
  'synthetic/brady': (
    calls: 355,
    alerts: [('sustained_bradycardia', 147.5, 164.0)],
    recordings: 1,
  ),
  'synthetic/profound': (
    calls: 355,
    alerts: [
      ('sustained_bradycardia', 142.5, 164.0),
      ('profound_bradycardia', 147.5, 164.0),
    ],
    recordings: 2,
  ),
  'synthetic/svt': (
    calls: 363,
    alerts: [('fast_narrow', 170.0, 176.5)],
    recordings: 2,
  ),
  'synthetic/svt_jitter': (calls: 362, alerts: [], recordings: 1),
  'synthetic/pvc': (calls: 402, alerts: [], recordings: 3),
  'synthetic/noise': (
    calls: 285,
    alerts: [('VF/VT', 135.0, 139.0)],
    recordings: 1,
  ),
  'synthetic/lead_off': (
    calls: 260,
    alerts: [('check_patch', 127.5, 130.0)],
    recordings: 0,
  ),
  'synthetic/wct': (
    calls: 285,
    alerts: [('WCT', 157.112, 164.0)],
    recordings: 3,
  ),
  'synthetic/small': (
    calls: 122,
    alerts: [('small_signal', 40.0, 44.0)],
    recordings: 0,
  ),
  'gap/packet_lost': (calls: 332, alerts: [], recordings: 0),
  'gap/link_down': (
    calls: 332,
    alerts: [('check_patch', 110.0, 112.5)],
    recordings: 0,
  ),
  'gap/lead_off': (
    calls: 330,
    alerts: [('check_patch', 107.5, 110.0)],
    recordings: 0,
  ),
  'gap/lead_off_while_down': (
    calls: 331,
    alerts: [('check_patch', 110.0, 112.5)],
    recordings: 0,
  ),
  'gap/restart': (
    calls: 330,
    alerts: [('check_patch', 110.0, 112.5)],
    recordings: 0,
  ),
  'gap/charging': (calls: 331, alerts: [], recordings: 0),
  'cinc/a142s': (calls: 303, alerts: [('pause', 300.0, 300.0)], recordings: 2),
  'cinc/b124s': (calls: 332, alerts: [('AF/AFL', 75.0, 79.0)], recordings: 0),
  'cinc/a103l': (calls: 303, alerts: [], recordings: 0),
  'fantasia/f1o02': (calls: 332, alerts: [], recordings: 0),
  'cinc/t106s': (calls: 303, alerts: [('AF/AFL', 75.0, 79.0)], recordings: 1),
  'cinc/v131l': (calls: 332, alerts: [], recordings: 1),
  'cinc/f450s': (
    calls: 332,
    alerts: [
      ('small_signal', 40.0, 44.0),
      ('pause', 40.0, 44.0),
      ('asystole', 47.5, 51.5),
      ('profound_bradycardia', 72.5, 94.0),
      ('profound_bradycardia', 127.5, 144.0),
      ('VF/VT', 290.0, 294.0),
    ],
    recordings: 7,
  ),
};

/// 8-5 A: the totals over the 26 cases, written before the first run.
const _callsTotals = (
  calls: 8526,
  held: 119,
  byName: {
    'on_shockable': 3092,
    'on_rate': 2728,
    'on_beat_check': 778,
    'on_beats': 752,
    'on_template_beats': 601,
    'on_rhythm': 490,
    'on_patch_template': 28,
    'set_baseline': 28,
    'flush': 26,
    'on_fast_narrow': 3,
  },
  alerts: 25,
  recordings: 26,
  cases: 26,
);

/// munji-ai's tests/test_ble_stream.py, check by check: the same names, the
/// same steps.
void _bleStreamChecks() {
  const p = PacketStream.periodS;
  const on = 0, off = DeviceConfig.leadOffAny;
  const streaming = 1 << PacketStream.streamingBit;
  const charging = 1 << PacketStream.chargingBit;

  group('test_ble_stream.py', () {
    // in one connection
    test('the next packet: samples only', () {
      final (s, t) = _started();
      expect(_kinds(s.packet(_pkt(110, 7), t + p)), ['samples']);
    });
    test("the samples are the packet's, with the lead status", () {
      final (s, t) = _started();
      final got = s.packet(_pkt(110, 7), t + p);
      final first = got[0] as StreamSamples;
      // np.allclose: |a - b| <= 1e-8 + 1e-5 |b|
      final b = 7 * AiInput.mvPerCount;
      expect(
        first.mv.every((a) => (a - b).abs() <= 1e-8 + 1e-5 * b.abs()),
        isTrue,
      );
      expect(first.leadOff, isFalse);
    });
    test('65535 then 0: the next packet', () {
      final (s, t) = _started(65530, 6);
      expect(_kinds(s.packet(_pkt(0), t + p)), ['samples']);
    });
    test('a duplicate: ignored', () {
      final (s, t) = _started();
      s.packet(_pkt(110), t + p);
      final got = s.packet(_pkt(110), t + 2 * p);
      expect(got, isEmpty);
      expect(s.counts['duplicates'], 1);
    });
    test(
      '3 packets lost: 24 samples missing (bluetooth), the same measurement',
      () {
        final (s, t) = _started();
        final got = s.packet(_pkt(113), t + 4 * p);
        expect(_missing(got), [(24, 'bluetooth')]);
        expect(_kinds(got), isNot(contains('new_measurement')));
      },
    );
    test('a late packet in one connection: the clock not read', () {
      final (s, t) = _started();
      final got = s.packet(_pkt(111), t + 30.0);
      expect(_missing(got), [(8, 'bluetooth')]);
      expect(_kinds(got), isNot(contains('new_measurement')));
    });

    // lead off and status
    test('a lead off: the second before marked off, stopped (patch)', () {
      final (s, t) = _started();
      expect(_plain(s.lead(off, t)), [
        ['lead_off_back', 250],
        ['stopped', 'patch'],
      ]);
    });
    test(
      'the sequence + 1 after 35 s: the gap from the clock, a new measurement',
      () {
        final (s, t) = _started();
        s.lead(off, t);
        s.lead(on, t + 34.0);
        final got = s.packet(_pkt(110), t + 35.0);
        final nClock = (pyRound(35.0 / p) - 1) * DeviceConfig.samplesPerPacket;
        expect(_missing(got), [(nClock, 'patch')]);
        final k = _kinds(got);
        expect(k.sublist(k.length - 2), ['new_measurement', 'samples']);
      },
    );
    test('streaming off: stopped (patch)', () {
      final (s, t) = _started();
      expect(_plain(s.status(0, t + 0.5)), [
        ['stopped', 'patch'],
      ]);
    });
    test('the same status again: nothing more', () {
      final (s, t) = _started();
      s.status(0, t + 0.5);
      expect(s.status(0, t + 2.5), isEmpty);
    });
    test('then the next packet: a new measurement', () {
      final (s, t) = _started();
      s.status(0, t + 0.5);
      s.status(0, t + 2.5);
      expect(
        _kinds(s.packet(_pkt(110), t + 40.0)),
        contains('new_measurement'),
      );
    });
    test('charging: stopped (intended)', () {
      final (s, t) = _started();
      expect(_plain(s.status(charging, t + 0.5)), [
        ['stopped', 'intended'],
      ]);
    });
    test('the link down after it: still intended', () {
      final (s, t) = _started();
      s.status(charging, t + 0.5);
      s.disconnected(t + 1.0);
      expect(s.stoppedCause, GapCause.intended);
    });
    test('back on: a new measurement, the gap intended', () {
      final (s, t) = _started();
      s.status(charging, t + 0.5);
      s.disconnected(t + 1.0);
      s.connected(t + 600.0);
      s.status(streaming, t + 600.5);
      final got = s.packet(_pkt(110), t + 631.0);
      expect(_kinds(got), contains('new_measurement'));
      expect(_missing(got)[0].$2, 'intended');
    });
    test('a streaming status: nothing', () {
      final (s, t) = _started();
      s.status(streaming, t + 0.5);
      expect(s.stoppedCause, isNull);
      expect(s.newPending, isFalse);
    });

    // a new connection
    test('down 60 s, the jump on the clock: the same measurement, 1874 packets '
        'missing', () {
      final (s, t) = _started();
      s.disconnected(t + 0.1);
      s.connected(t + 59.0);
      final got = s.packet(_pkt(109 + 1875), t + 60.0);
      expect(_missing(got), [(1874 * 8, 'bluetooth')]);
      expect(_kinds(got), isNot(contains('new_measurement')));
    });
    test('a lead off while down (the jump 20 s, the clock 60 s): a new '
        'measurement', () {
      final (s, t) = _started();
      s.disconnected(t + 0.1);
      s.connected(t + 59.0);
      final got = s.packet(_pkt(109 + 625), t + 60.0);
      expect(_kinds(got), contains('new_measurement'));
      expect(_missing(got)[0].$1, (pyRound(60.0 / p) - 1) * 8);
    });
    test('switched on again (the sequence from 0): a new measurement', () {
      final (s, t) = _started();
      s.disconnected(t + 0.1);
      s.connected(t + 45.0);
      expect(_kinds(s.packet(_pkt(0), t + 45.0)), contains('new_measurement'));
    });
    test('down 40 min (past the turn): a new measurement', () {
      final (s, t) = _started();
      s.disconnected(t + 0.1);
      s.connected(t + 2400.0);
      expect(
        _kinds(s.packet(_pkt((109 + 75000) % 65536), t + 2400.0)),
        contains('new_measurement'),
      );
    });
    for (final (offS, isNew) in [(1.9, false), (2.1, true)]) {
      test('the clock $offS s off the jump: ${isNew ? 'new' : 'the same'}', () {
        final (s, t) = _started();
        s.disconnected(t + 0.1);
        s.connected(t + 50.0);
        final got = s.packet(_pkt(109 + 1875), t + 1875 * p + offS);
        expect(_kinds(got).contains('new_measurement'), isNew);
      });
    }
    test('a reconnection with the next number on the clock: the same '
        'measurement', () {
      final (s, t) = _started();
      s.connected(t + 1.0);
      expect(_kinds(s.packet(_pkt(110), t + 1.0 + p)), ['samples']);
    });
    test('the last number is not reset by a connection', () {
      final (s, t) = _started();
      s.connected(t + 1.0);
      s.packet(_pkt(110), t + 1.0 + p);
      expect(s.lastSeq, 110);
    });
  });
}

/// test_ble_stream.py's pkt: one packet of 8 samples of [value], numbered
/// [seq] (wrapping at 65536), as ble_packets.pack lays it out.
Uint8List _pkt(int seq, [int value = 0]) {
  final b = ByteData(DeviceConfig.expectedPacketBytes);
  b.setUint16(0, seq % PacketStream.sequenceMod, Endian.little);
  for (var i = 0; i < DeviceConfig.samplesPerPacket; i++) {
    b.setInt16(2 + 2 * i, value, Endian.little);
  }
  return b.buffer.asUint8List();
}

/// test_ble_stream.py's started: connected at t = 0 with the leads on and
/// [n] packets in a row from [seq0]; the stream and the last t.
(PacketStream, double) _started([int seq0 = 100, int n = 10]) {
  final s = PacketStream();
  s.connected(0.0);
  s.lead(0, 0.0);
  var t = 0.0;
  for (var k = 0; k < n; k++) {
    t = (k + 1) * PacketStream.periodS;
    s.packet(_pkt(seq0 + k), t);
  }
  return (s, t);
}

String _kind(StreamItem it) => switch (it) {
  StreamSamples() => 'samples',
  StreamMissing() => 'missing',
  StreamNewMeasurement() => 'new_measurement',
  StreamLeadOffBack() => 'lead_off_back',
  StreamStopped() => 'stopped',
};

List<String> _kinds(List<StreamItem> items) => [
  for (final i in items) _kind(i),
];

List<(int, String)> _missing(List<StreamItem> items) => [
  for (final i in items)
    if (i is StreamMissing) (i.n, i.cause.name),
];

/// The items as test_ble_stream.py compares them, for those without samples:
/// [kind, value].
List<List<Object>> _plain(List<StreamItem> items) => [
  for (final i in items)
    switch (i) {
      StreamLeadOffBack(:final n) => ['lead_off_back', n],
      StreamStopped(:final cause) => ['stopped', cause.name],
      StreamMissing(:final n, :final cause) => ['missing', n, cause.name],
      StreamNewMeasurement() => ['new_measurement'],
      StreamSamples() => ['samples'],
    },
];

/// One event of a case: its time on the phone's clock, its kind, its value,
/// and its place before sorting.
class _Event {
  _Event(this.t, this.kind, this.value, this.index);

  final double t;
  final String kind;
  final Object? value;
  final int index;
}

/// export/app_golden_v2.py EVENT_ORDER: at the same t a packet first, then
/// lead, status, disconnected, connected, clock.
const _eventOrder = {
  'packet': 0,
  'lead': 1,
  'status': 2,
  'disconnected': 3,
  'connected': 4,
  'clock': 5,
};

/// export/app_golden_v2.py event_list: the packets of each arrival run (one
/// every PERIOD_S from its t), then the other events as the file lists them,
/// sorted by (round(t, 9), EVENT_ORDER). Python's sort is stable and Dart's
/// is not, so the place before sorting breaks the last ties.
List<_Event> _eventList(Uint8List packets, List arrivals, List events) {
  final size = DeviceConfig.expectedPacketBytes;
  final out = <_Event>[];
  for (final a in arrivals.cast<List>()) {
    final first = a[0] as int, count = a[1] as int;
    final t0 = (a[2] as num).toDouble();
    for (var k = 0; k < count; k++) {
      final i = first + k;
      out.add(
        _Event(
          t0 + k * PacketStream.periodS,
          'packet',
          Uint8List.sublistView(packets, i * size, (i + 1) * size),
          out.length,
        ),
      );
    }
  }
  for (final e in events.cast<List>()) {
    out.add(_Event((e[0] as num).toDouble(), e[1] as String, e[2], out.length));
  }
  final key = [for (final e in out) _pyRoundScaled(e.t, 9)];
  out.sort((a, b) {
    var c = key[a.index].compareTo(key[b.index]);
    if (c != 0) return c;
    c = _eventOrder[a.kind]! - _eventOrder[b.kind]!;
    return c != 0 ? c : a.index - b.index;
  });
  return out;
}

/// Python's round(x, digits) as a sort key: x * 10^digits rounded to an
/// integer, a tie to the even one, on x's exact value (as CPython rounds a
/// float), worked out from the double's bits with BigInt. Python then takes
/// the double nearest that decimal; for the times here (under 10^6 s) two
/// keys are equal exactly when those doubles are, and in the same order.
BigInt _pyRoundScaled(double x, int digits) {
  if (!x.isFinite) throw ArgumentError('round of $x');
  final bits = ByteData(8)..setFloat64(0, x);
  final hi = bits.getUint32(0), lo = bits.getUint32(4);
  final negative = hi >> 31 == 1;
  final exponent = (hi >> 20) & 0x7FF;
  var mantissa = BigInt.from(hi & 0xFFFFF) << 32 | BigInt.from(lo);
  int e;
  if (exponent == 0) {
    e = -1074;
  } else {
    mantissa |= BigInt.one << 52;
    e = exponent - 1075;
  }
  // |x| = mantissa * 2^e exactly
  final scaled = mantissa * BigInt.from(10).pow(digits);
  BigInt q;
  if (e >= 0) {
    q = scaled << e;
  } else {
    final s = -e;
    q = scaled >> s;
    final r = scaled - (q << s);
    final half = BigInt.one << (s - 1);
    if (r > half || (r == half && q.isOdd)) q += BigInt.one;
  }
  return negative ? -q : q;
}

/// JSON has no NaN or infinity: a number that is not finite is not known,
/// and is written as null.
Object? _jsonReady(Object? v) {
  if (v is double) return v.isFinite ? v : null;
  if (v is Map) return v.map((k, u) => MapEntry(k as String, _jsonReady(u)));
  if (v is List) return v.map(_jsonReady).toList();
  return v;
}

/// app_reference.py mark_lead_off's check, on AiSignal with stand-in models:
/// samples a tick has read cannot be marked lead off.
void _leadOffCheck() {
  final AiModels standIn = (
    gate: (_) => 1.0,
    beat: (w) => Float32List(w.length * BeatPost.classes.length),
    shockable: (_) => 0.0,
    rhythm: (_) => Float32List(3),
    pVt: (_) => 0.5,
    wide: (_) => 0.0,
    comparator: (_) => 0.0,
  );
  const p = PacketStream.periodS;
  const off = DeviceConfig.leadOffAny;
  // connected with the leads on, then [packets] packets in a row; the
  // signal side and the last t
  (AiSignal, double) started(int packets) {
    final sig = AiSignal(standIn);
    sig.timeline.connected(0.0);
    sig.timeline.lead(0, 0.0);
    var t = 0.0;
    for (var k = 0; k < packets; k++) {
      t = (k + 1) * p;
      sig.timeline.packet(_pkt(100 + k), t);
    }
    return (sig, t);
  }

  group('mark_lead_off check', () {
    test('samples still coming: a lead off marks the second before it', () {
      final (sig, t) = started(1000); // 8000 samples
      expect(sig.nextTick - AiSignal.tick, lessThan(8000 - 250));
      sig.timeline.lead(off, t);
      final f = sig.timeline.flags;
      expect(f.sublist(7750, 8000).every((v) => v == 1), isTrue);
      expect(f[7749], 0);
    });
    test('samples stopped, the second before not read yet: no error', () {
      final (sig, t) = started(1000); // 8000 % 625 = 500, not under 250
      sig.timeline.status(0, t); // not streaming: the samples stop
      expect(sig.timeline.stopped, isTrue);
      expect(sig.nextTick - AiSignal.tick, 7500);
      sig.timeline.lead(off, t);
      expect(sig.timeline.flags[7750], 1);
    });
    test('samples stopped, the second before read by a tick: an error', () {
      final (sig, t) = started(1100); // 8800 % 625 = 50, under 250
      sig.timeline.status(0, t);
      expect(sig.nextTick - AiSignal.tick, 8750);
      expect(() => sig.timeline.lead(off, t), throwsStateError);
    });
  });
}
