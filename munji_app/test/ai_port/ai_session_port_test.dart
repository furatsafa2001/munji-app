import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/ai/ai_calls.dart';
import 'package:munji_app/ai/ai_session.dart';
import 'package:munji_app/ai/ai_signal.dart';
import 'package:munji_app/ai/ai_worker.dart';
import 'package:munji_app/ai/decision_layer.dart' show Alert, RecordingRequest;
import 'package:munji_app/ai/rate_rules.dart' show pyRound;

import 'golden_v2_feed.dart' show GoldenEvent, feedEvents, goldenEventList;

/// L2a: the AI session (AiSession: one wear, trimming on, its outputs as
/// plain data) and its background isolate (AiWorkerClient), against
/// munji-ai's version 2 golden file, with the app's models built from
/// their bytes (AiModelBytes.fromAssets, then build: each model's
/// fromBuffer, the namer's fromJson), the events as golden_v2_feed.dart
/// feeds them.
///
///   flutter test test/ai_port/ai_session_port_test.dart
///
/// MUNJI_GOLDEN_V2  the golden file (default: munji-ai beside this
///                  repository's folder, as app_golden_v2_port_test.dart);
///                  missing: B and C are skipped, with the reason.
///
/// Expected (19 December 2026, L2a, written before the first run):
///
/// - B. AiSession in the test's own isolate, each case's events, then
///   stop(). Each case also runs as R (L1's reference run: an AiSignal with
///   an AiCalls, nothing trimmed) to compare with.
///   - Alerts: R's, in every field and at; 25 in all (8-5's table).
///   - Strips: one for each recording request, in R's order, 26 in all; 23
///     complete; 3 cut at the wear's end (complete false): synthetic/pvc
///     example:PAC from sample 89,302, 698 samples; cinc/v131l example:PVC
///     from 74,121, 879 samples; cinc/f450s VF/VT from 65,000, 10,000
///     samples. cinc/a142s example:PAC starts at -1.816 s: from sample 0,
///     2,046 samples, complete. The rest: 15,000 samples for an alert's
///     strip (60 s), 2,500 for an example (10 s). Each strip's mv and flags
///     R's timeline raw and flags on its samples, bit for bit (NaN with
///     NaN).
///   - Reports: the final report jsonEncode of R's report(), in each case;
///     21 periodic reports in all, one in each case with 75,000 samples or
///     more (samples ~/ 75,000); none in synthetic/asystole,
///     synthetic/noise, synthetic/lead_off, synthetic/wct and
///     synthetic/small.
///   - Health: 778 in all, samples ~/ 2,500 in each case (30 in a 300 s
///     case).
///   - No rows and no calls kept: the session's AiCalls calls empty, every
///     row list of its AiSignal empty.
/// - C. AiWorkerClient: the same 26 cases through the isolate, each case's
///   events sent in batches of 8, then stop(): every output B's, in the
///   same order (alerts, strips with mv bit for bit, reports the same JSON
///   text, health); no AiWorkerFailed; the stream closes and no worker
///   isolate is left. The time against B's printed.
/// - D. start with the beat model's bytes cut in half fails with the
///   worker's message (an AiWorkerError: the beat model did not build); no
///   worker isolate is left running.
///
/// The first run (19 December 2026) gave one difference from the above: in
/// cinc/f450s the strips do not go in R's order. Its example:PAC (requested
/// at 64.0 s, ending at 62.904 s) is ready at once, before asystole
/// (requested at 51.5 s, ending at 77.5 s), and AiSession sends each strip
/// as soon as its end has come (its step 3). The project owner's decision,
/// 19 December 2026: keep sending each strip as soon as it is ready. So
/// the strips' order expected is R's, except in cinc/f450s, where
/// example:PAC comes before asystole; all else as above.
///
/// Result (19 December 2026, munji_ai 4da96f1, a macOS computer): every
/// test passed, 55. B: 25 alerts, R's; 26 strips, 23 complete and 3 cut
/// (synthetic/pvc example:PAC 89,302, 698 samples; cinc/v131l example:PVC
/// 74,121, 879; cinc/f450s VF/VT 65,000, 10,000), each R's raw and flags
/// bit for bit; 21 periodic reports, none in the five; the final reports
/// R's; 778 health; no calls and no rows kept. C: every output of the 26
/// cases B's, in the same order, no AiWorkerFailed, no worker left; B
/// 17.1 s, C 18.1 s in all (the first run, before the decision: 17.1 s
/// and 17.2 s). D: "the beat model did not build: Invalid argument(s):
/// Unable to create model from buffer", no worker left.
///
/// L2b (19 December 2026): the client now starts each session with an
/// AiSessionStart and reports a failure with an AiSessionFailed (in place
/// of AiWorkerFailed, which L2b removed). C ignores the AiSessionStart at
/// the head of the outputs, and expects no AiSessionFailed; all else as
/// above.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized(); // rootBundle, for the bytes
  final v2File = File(
    Platform.environment['MUNJI_GOLDEN_V2'] ??
        '../../../munji-ai/exports/app_reference_golden_v2.json',
  );

  late AiModelBytes bytes;
  late AiBuiltModels built;
  setUpAll(() async {
    bytes = await AiModelBytes.fromAssets();
    built = bytes.build();
  });
  tearDownAll(() => built.close());

  test('D. a model that does not build', () async {
    final cut = AiModelBytes(
      gate: bytes.gate,
      beat: Uint8List.sublistView(bytes.beat, 0, bytes.beat.length ~/ 2),
      shockable: bytes.shockable,
      rhythm: bytes.rhythm,
      wide: bytes.wide,
      comparator: bytes.comparator,
      namer: bytes.namer,
    );
    Object? error;
    try {
      await AiWorkerClient.start(cut);
    } catch (e) {
      error = e;
    }
    // ignore: avoid_print
    print('D: $error; worker isolates running: ${AiWorkerClient.running}');
    expect(
      error,
      isA<AiWorkerError>().having(
        (e) => e.message,
        'message',
        startsWith('the beat model did not build: '),
      ),
    );
    expect(AiWorkerClient.running, 0);
  });

  if (!v2File.existsSync()) {
    test(
      'B and C, version 2',
      () {},
      skip: 'no golden file at ${v2File.path} (set MUNJI_GOLDEN_V2)',
    );
    return;
  }
  final golden = jsonDecode(v2File.readAsStringSync()) as Map;
  final cases = (golden['cases'] as List).cast<Map<String, dynamic>>();
  List<GoldenEvent> eventsOf(Map<String, dynamic> c) {
    final input = c['input'] as Map<String, dynamic>;
    return goldenEventList(
      base64.decode(input['packets_b64'] as String),
      input['arrivals'] as List,
      input['events'] as List,
    );
  }

  final b = <String, ({List<Object?> outputs, double seconds})>{};
  final t = (
    alerts: <int>[0],
    strips: <int>[0],
    complete: <int>[0],
    cut: <String>[],
    periodic: <int>[0],
    none: <String>[],
    health: <int>[0],
  );

  group('B. AiSession', () {
    for (final c in cases) {
      final name = c['name'] as String;
      test(name, () {
        final events = eventsOf(c);
        // R: the reference run
        final rc = AiCalls();
        final r = AiSignal(built.models, calls: rc);
        expect(feedEvents(r, events), 0, reason: 'packets refused');
        r.finish();
        // the session
        final outs = <AiOutput>[];
        final s = AiSession(built.models, outs.add);
        final clock = Stopwatch()..start();
        for (final e in events) {
          s.event(_aiEvent(e));
        }
        s.stop();
        clock.stop();
        b[name] = (
          outputs: [for (final o in outs) _canonOut(o)],
          seconds: clock.elapsedMicroseconds / 1e6,
        );
        final n = s.signal.timeline.samples;
        expect(n, r.timeline.samples);

        // alerts
        final alerts = outs.whereType<AiAlertOut>().toList();
        expect(
          _diff(
            [
              for (final a in alerts) [_canon(a.alert), a.at],
            ],
            [
              for (final a in rc.alerts) [_canon(a.alert), a.at],
            ],
          ),
          isNull,
          reason: 'alerts',
        );
        t.alerts[0] += alerts.length;

        // strips
        // R's order; in cinc/f450s example:PAC (ready at once) before
        // asystole (ready later), as each strip goes once it is ready
        final order = [for (final x in rc.recordings) x.request];
        if (name == 'cinc/f450s') {
          final pac = order.indexWhere((q) => q.reason == 'example:PAC');
          final asystole = order.indexWhere((q) => q.reason == 'asystole');
          expect(asystole, lessThan(pac));
          order.insert(asystole, order.removeAt(pac));
        }
        final strips = outs.whereType<AiStripOut>().toList();
        expect(strips.length, order.length, reason: 'strips');
        for (var i = 0; i < strips.length; i++) {
          final st = strips[i], q = order[i];
          expect(_diff(_canon(st.request), _canon(q)), isNull, reason: 'strip');
          final s0 = math.max(0, pyRound(q.start * AiSignal.fs));
          final s1 = pyRound(q.end * AiSignal.fs);
          final len = st.mv.length;
          expect(st.firstSample, s0, reason: 'strip $i first sample');
          expect(st.flags.length, len);
          expect(len, st.complete ? s1 - s0 : n - s0, reason: 'strip $i');
          expect(st.complete, s1 <= n, reason: 'strip $i complete');
          final example = q.reason.startsWith('example:');
          if (name == 'cinc/a142s' && q.start < 0) {
            expect([s0, len, st.complete], [0, 2046, true]);
          } else if (st.complete) {
            expect(len, example ? 2500 : 15000, reason: 'strip $i length');
          }
          expect(
            _diff(_bits(st.mv), _bits(r.timeline.raw.sublist(s0, s0 + len))),
            isNull,
            reason: 'strip $i mv',
          );
          expect(
            st.flags,
            orderedEquals(r.timeline.flags.sublist(s0, s0 + len)),
            reason: 'strip $i flags',
          );
          if (st.complete) {
            t.complete[0]++;
          } else {
            t.cut.add('$name ${q.reason} $s0 $len');
          }
        }
        t.strips[0] += strips.length;

        // reports
        final reports = outs.whereType<AiReportOut>().toList();
        expect(outs.last, isA<AiReportOut>());
        expect(reports.last.kind, 'final');
        expect(reports.last.json, jsonEncode(rc.report()), reason: 'final');
        final periodic = reports.where((x) => x.kind == 'periodic').length;
        expect(periodic, n ~/ 75000, reason: 'periodic reports');
        expect(reports.length, periodic + 1);
        t.periodic[0] += periodic;
        if (periodic == 0) t.none.add(name);

        // health
        final health = outs.whereType<AiHealthOut>().length;
        expect(health, n ~/ 2500, reason: 'health');
        t.health[0] += health;

        // nothing kept
        final sig = s.signal;
        expect(s.calls.calls, isEmpty);
        expect([
          sig.gateRows.length,
          sig.beatRows.length,
          sig.shockRows.length,
          sig.rhythmRows.length,
          sig.rateRows.length,
          sig.comparatorRows.length,
          sig.fastNarrowRows.length,
          sig.fastNarrowRuns.length,
          sig.beatChecks.length,
        ], List.filled(9, 0));
        // ignore: avoid_print
        print(
          'B $name: $n samples; ${alerts.length} alerts, ${strips.length} '
          'strips, $periodic periodic, $health health; '
          '${b[name]!.seconds.toStringAsFixed(2)} s',
        );
      });
    }
    test('B. the totals', () {
      // ignore: avoid_print
      print(
        'B totals: ${t.alerts[0]} alerts, ${t.strips[0]} strips '
        '(${t.complete[0]} complete, cut: ${t.cut}), ${t.periodic[0]} '
        'periodic (none in ${t.none}), ${t.health[0]} health',
      );
      expect(t.alerts[0], 25);
      expect(t.strips[0], 26);
      expect(t.complete[0], 23);
      // case, first sample and samples (the reason printed above)
      expect(
        {
          for (final c in t.cut)
            [for (final (i, w) in c.split(' ').indexed) i != 1 ? w : null]
                .whereType<String>()
                .join(' '),
        },
        {
          'synthetic/pvc 89302 698',
          'cinc/v131l 74121 879',
          'cinc/f450s 65000 10000',
        },
      );
      expect(t.periodic[0], 21);
      expect(t.none.toSet(), {
        'synthetic/asystole',
        'synthetic/noise',
        'synthetic/lead_off',
        'synthetic/wct',
        'synthetic/small',
      });
      expect(t.health[0], 778);
    });
  });

  group('C. AiWorkerClient', () {
    var bTotal = 0.0, cTotal = 0.0;
    for (final c in cases) {
      final name = c['name'] as String;
      test(name, () async {
        final mine = b[name];
        expect(mine, isNotNull, reason: 'B did not run');
        final events = [for (final e in eventsOf(c)) _aiEvent(e)];
        final clock = Stopwatch()..start();
        final client = await AiWorkerClient.start(bytes);
        final outs = client.outputs.toList();
        for (var i = 0; i < events.length; i += 8) {
          client.send(events.sublist(i, math.min(i + 8, events.length)));
        }
        await client.stop();
        final got = await outs;
        clock.stop();
        final seconds = clock.elapsedMicroseconds / 1e6;
        bTotal += mine!.seconds;
        cTotal += seconds;
        // ignore: avoid_print
        print(
          'C $name: ${got.length} outputs; B ${mine.seconds.toStringAsFixed(2)}'
          ' s, C ${seconds.toStringAsFixed(2)} s',
        );
        // L2b: the AiSessionStart at the head is not the session's
        expect(got.first, isA<AiSessionStart>());
        expect(got.whereType<AiSessionFailed>(), isEmpty);
        expect(
          _diff([for (final o in got.skip(1)) _canonOut(o)], mine.outputs),
          isNull,
        );
        expect(AiWorkerClient.running, 0);
      });
    }
    test('C. the time', () {
      // ignore: avoid_print
      print(
        'C totals: B ${bTotal.toStringAsFixed(1)} s, C '
        '${cTotal.toStringAsFixed(1)} s',
      );
    });
  });
}

/// A golden event as the app's service will give it to the worker.
AiEvent _aiEvent(GoldenEvent e) => switch (e.kind) {
  'packet' => AiEvent.packet(e.value as Uint8List, e.t),
  'lead' => AiEvent.lead(e.value as int, e.t),
  'status' => AiEvent.status(e.value as int, e.t),
  'connected' => AiEvent.connected(e.t),
  'disconnected' => AiEvent.disconnected(e.t),
  'clock' => AiEvent.clock(e.t),
  _ => throw ArgumentError('event ${e.kind}'),
};

/// An output as lists and plain values, for [_diff]; mv bit for bit.
List<Object?> _canonOut(AiOutput o) => switch (o) {
  AiAlertOut() => ['alert', _canon(o.alert), o.at],
  AiStripOut() => [
    'strip',
    _canon(o.request),
    o.firstSample,
    _bits(o.mv),
    o.flags.toList(),
    o.complete,
  ],
  AiHealthOut() => [
    'health',
    o.at,
    o.samples,
    o.now,
    o.nextTick,
    o.heldSamples,
    o.capacity,
    _canon(o.counts),
  ],
  AiReportOut() => ['report', o.kind, o.at, o.json],
  AiSessionStart() => ['start', o.session, o.t],
  AiSessionFailed() => [
    'failed',
    o.session,
    o.t,
    o.cause,
    o.message,
    o.stack,
    _canon(o.state),
  ],
  AiNoticeOut() => ['notice', _canon(o.alert), o.t],
};

/// Each value's bits; NaN as 'NaN' (NaN with NaN).
List<Object> _bits(Float64List mv) {
  final bits = Int64List.sublistView(Float64List.fromList(mv));
  return [for (var i = 0; i < mv.length; i++) mv[i].isNaN ? 'NaN' : bits[i]];
}

/// [v] as lists, maps and plain values (trim_port_test.dart's, for what an
/// output carries).
Object? _canon(Object? v) => switch (v) {
  null || bool() || num() || String() => v,
  List() => [for (final x in v) _canon(x)],
  Map() => {for (final e in v.entries) '${e.key}': _canon(e.value)},
  Alert() => [v.t, v.kind, v.severity, v.source, v.detail, _canon(v.evidence)],
  RecordingRequest() => [v.t, v.start, v.end, v.reason, v.shadowName],
  _ => throw ArgumentError('no plain form for ${v.runtimeType}'),
};

/// The first place where [a] and [b] differ, exactly (a double equal to
/// itself, NaN to NaN), or null (trim_port_test.dart's).
String? _diff(Object? a, Object? b, [String at = '']) {
  if (a is double && b is double) {
    return a == b || (a.isNaN && b.isNaN) ? null : '$at: $a, then $b';
  }
  if (a is List && b is List) {
    if (a.length != b.length) {
      return '$at: ${a.length} items, then ${b.length}';
    }
    for (var i = 0; i < a.length; i++) {
      final d = _diff(a[i], b[i], '$at[$i]');
      if (d != null) return d;
    }
    return null;
  }
  if (a is Map && b is Map) {
    if (a.length != b.length || !a.keys.every(b.containsKey)) {
      return '$at: keys ${a.keys.toList()}, then ${b.keys.toList()}';
    }
    for (final k in a.keys) {
      final d = _diff(a[k], b[k], '$at.$k');
      if (d != null) return d;
    }
    return null;
  }
  if (a.runtimeType != b.runtimeType || a != b) return '$at: $a, then $b';
  return null;
}
