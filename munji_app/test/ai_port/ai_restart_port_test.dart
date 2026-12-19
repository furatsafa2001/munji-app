import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/ai/ai_session.dart';
import 'package:munji_app/ai/ai_signal.dart' show AiModels;
import 'package:munji_app/ai/ai_worker.dart';
import 'package:munji_app/ai/beat_windows.dart' show BeatPost;
import 'package:munji_app/ai/decision_layer.dart' show Alert, RecordingRequest;
import 'package:munji_app/ai/packet_stream.dart' show PacketStream;
import 'package:munji_app/services/device_config.dart';

import 'golden_v2_feed.dart' show GoldenEvent, goldenEventList;

/// L2b: a software error starts a new session. AiWorkerClient as the
/// supervisor (decision 2 of the design): a fault ends the session with an
/// AiSessionFailed and starts a new one, with a notice; the loop guard
/// stops monitoring at the third failure within 10 minutes; the watchdog
/// takes a batch not acked in time as a failure. Against munji-ai's
/// version 2 golden file, with the app's models from their bytes, the
/// events as golden_v2_feed.dart lists them.
///
///   flutter test test/ai_port/ai_restart_port_test.dart
///
/// MUNJI_GOLDEN_V2  the golden file (default: munji-ai beside this
///                  repository's folder); missing: C to G are skipped.
///
/// The tests with a fault send a batch of 8 events, then await idle(), so
/// which batch reaches which session is fixed, not a matter of timing.
/// Times are service times (the events' t), unless said.
///
/// Expected (19 December 2026, L2b, written before the first run):
///
/// - B. AiRestartGuard alone, the failure times in seconds: 0, 100, 599.9:
///   restart, restart, stop; 0, 100, 600: restart, restart, restart; 0,
///   100, 650, 690: restart, restart, restart, stop.
/// - C. No fault: the 26 cases through the supervised client, in batches of
///   8, then stop(): each AiSessionStart(1, the t of its first event), then
///   the outputs of an AiSession fed the same events in the test's isolate
///   (L2a's), exactly; no notice, no AiSessionFailed; no worker left.
/// - D. One exception (synthetic/vf, exception from 60 s, once). The order:
///   AiSessionFailed(1, software_error), its message with "injected fault",
///   its t from 60 to 62.5 s (the first tick after 60 s); the error report
///   of session 1 (any strips of session 1 before it, complete false); the
///   monitoring_restart notice (info, source device, cause
///   software_error, audience patient_and_caregiver, its t the failure's);
///   AiSessionStart(2), its t the failure's. Session 2 starts with the
///   re-sent link (connected), status (16) and lead (0), at the failure's t.
///   Session 2: patch-on finds the template about 40 s into it (checked
///   with snapshot reports: patch_qrs_mv, set when the template is found,
///   is null 35 s into it and set 45 s into it); one VF/VT alert, its time
///   in the wear (session 2's start plus the alert's t) within 5 s of 132.5
///   s, the alert's time with no fault; at stop(), session 2's final
///   report, the last output. Neither session has another alert; one
///   failure, one notice; no worker left.
/// - E. The loop guard live (synthetic/clean, exception from 100 s, every
///   time). Sessions 1, 2 and 3 each fail: session 1 from 100 to 102.5 s,
///   the next two about 10 s after their start (the gate's first block, 5
///   s, once the filter's look-ahead has come; checked as more than 5 s and
///   at most 12.5 s, one tick past 10 s, and printed). In order, of the
///   sessions' starts, failures, error reports and notices: Start(1),
///   Failed(1), error report, restart notice; Start(2), Failed(2), error
///   report, restart notice; Start(3), Failed(3), error report;
///   monitoring_stopped (warning, its t the third failure's), the last
///   output, then outputs closes. Each start's t the failure's before it.
///   After it: no worker running; send does nothing; stop() completes at
///   once.
/// - F. The watchdog (synthetic/clean, hang from 100 s, once, watchdog 2
///   s): AiSessionFailed(1, no_response) 2 s to 3.5 s of wall time after
///   the hung batch was sent (checked every second), its t that batch's
///   last event's t (100 to 100.3 s); no error report; then the restart
///   notice (cause no_response) and AiSessionStart(2) (its t the
///   failure's), from a new worker. Session 2 runs to the end; its final
///   report, the last output, at stop(). Workers running: 1 after the
///   restart, 0 after stop().
/// - G. A worker that ends (synthetic/clean, die from 100 s, once):
///   AiSessionFailed(1, worker_ended), its t the dead batch's last event's
///   t; the restart notice (cause worker_ended); AiSessionStart(2) from a
///   new worker. Session 2's final report at stop(); no worker left.
///
/// Result (19 December 2026, munji_ai 4da96f1, a macOS computer): every
/// test passed, 31, as expected. C: the 26 cases AiSessionStart(1, 0.0)
/// then the session's outputs exactly. D: the failure at 61.504 s ("Bad
/// state: injected fault"; state samples 15,376, now 15,376, nextTick
/// 14,375, heldSamples 14,375, gaps 0); session 2 from 61.504 s with
/// connected, status 16 and lead 0 re-sent at it; patch_qrs_mv null 35 s
/// into session 2, 1.205 mV 45 s into it; one VF/VT alert at 70.0 s of
/// session 2, 131.504 s of the wear. E: failures at 101.504 s, then
/// 110.752 s (9.248 s after session 2's start) and 119.808 s (9.056 s
/// after session 3's). F: no_response at 100.192 s, the hung batch's last
/// t, 2.814 s of wall time after it was sent; Isolate.kill stopped the hung
/// worker; 1 worker running after the restart. G: worker_ended at 100.192
/// s ("the worker isolate ended").
void main() {
  TestWidgetsFlutterBinding.ensureInitialized(); // rootBundle, for the bytes

  test('B. the loop guard alone', () {
    List<String> run(List<double> times) {
      final guard = AiRestartGuard();
      return [for (final t in times) guard.onFailure(t).name];
    }

    expect(run([0, 100, 599.9]), ['restart', 'restart', 'stop']);
    expect(run([0, 100, 600]), ['restart', 'restart', 'restart']);
    expect(run([0, 100, 650, 690]), ['restart', 'restart', 'restart', 'stop']);
  });

  _alertFirstCheck();

  final v2File = File(
    Platform.environment['MUNJI_GOLDEN_V2'] ??
        '../../../munji-ai/exports/app_reference_golden_v2.json',
  );
  if (!v2File.existsSync()) {
    test(
      'C to G, version 2',
      () {},
      skip: 'no golden file at ${v2File.path} (set MUNJI_GOLDEN_V2)',
    );
    return;
  }
  late AiModelBytes bytes;
  late AiBuiltModels built;
  setUpAll(() async {
    bytes = await AiModelBytes.fromAssets();
    built = bytes.build();
  });
  tearDownAll(() => built.close());

  final golden = jsonDecode(v2File.readAsStringSync()) as Map;
  final cases = {
    for (final c in (golden['cases'] as List).cast<Map<String, dynamic>>())
      c['name'] as String: c,
  };
  List<AiEvent> eventsOf(String name) {
    final input = cases[name]!['input'] as Map<String, dynamic>;
    return [
      for (final e in goldenEventList(
        base64.decode(input['packets_b64'] as String),
        input['arrivals'] as List,
        input['events'] as List,
      ))
        _aiEvent(e),
    ];
  }

  group('C. no fault', () {
    for (final name in cases.keys) {
      test(name, () async {
        final events = eventsOf(name);
        final mine = <AiOutput>[];
        final s = AiSession(built.models, mine.add);
        for (final e in events) {
          s.event(e);
        }
        s.stop();
        final client = await AiWorkerClient.start(bytes);
        final outs = client.outputs.toList();
        for (var i = 0; i < events.length; i += 8) {
          client.send(events.sublist(i, math.min(i + 8, events.length)));
        }
        await client.stop();
        final got = await outs;
        expect(_canonOut(got.first), _canonOut(AiSessionStart(1, events[0].t)));
        expect(
          _diff(
            [for (final o in got.skip(1)) _canonOut(o)],
            [for (final o in mine) _canonOut(o)],
          ),
          isNull,
        );
        expect(got.whereType<AiNoticeOut>(), isEmpty);
        expect(got.whereType<AiSessionFailed>(), isEmpty);
        expect(AiWorkerClient.running, 0);
      });
    }
  });

  test('D. one exception', () async {
    final events = eventsOf('synthetic/vf');
    final snapshots = <double, Map>{};
    AiSessionStart? start2;
    final run = await _faultRun(
      bytes,
      events,
      AiFault.exception,
      fromT: 60,
      atBatch: (client, outs, lastT) {
        start2 ??= outs.map((o) => o.$1).whereType<AiSessionStart>().where((s) {
          return s.session == 2;
        }).firstOrNull;
        final s2 = start2;
        if (s2 == null) return;
        for (final at in [35.0, 45.0]) {
          if (lastT >= s2.t + at && !snapshots.containsKey(at)) {
            snapshots[at] = {};
            client.snapshot();
          }
        }
      },
    );
    final outs = run.outputs;
    final reports = outs.whereType<AiReportOut>().where((r) {
      return r.kind == 'snapshot';
    }).toList();
    final failed = outs.whereType<AiSessionFailed>().toList();
    final notices = outs.whereType<AiNoticeOut>().toList();
    final starts = outs.whereType<AiSessionStart>().toList();
    final alerts = outs.whereType<AiAlertOut>().toList();
    final fails = [
      for (final f in failed)
        '${f.session} ${f.cause} ${f.t} "${f.message}" ${f.state}',
    ];
    final qrs = [
      for (final r in reports) (jsonDecode(r.json) as Map)['patch_qrs_mv'],
    ];
    final wear = [
      for (final a in alerts)
        '${a.alert.kind} ${a.alert.t} (wear ${a.alert.t + starts.last.t})',
    ];
    final resent = [
      for (final e in run.client.resent[2] ?? <AiEvent>[])
        '${e.kind.name} ${e.value} ${e.t}',
    ];
    // ignore: avoid_print
    print(
      'D: failed $fails; starts '
      '${[for (final s in starts) '${s.session} ${s.t}']}; snapshots $qrs; '
      'alerts $wear; resent $resent',
    );
    expect(outs.first, isA<AiSessionStart>());
    expect(failed, hasLength(1));
    final f = failed.single;
    expect([f.session, f.cause], [1, 'software_error']);
    expect(f.message, contains('injected fault'));
    expect(f.t, inInclusiveRange(60, 62.5));
    final i = outs.indexOf(f);
    final j = outs.indexWhere((o) => o is AiSessionStart && o.session == 2);
    expect(j, greaterThan(i));
    final between = outs.sublist(i + 1, j);
    final strips = between.whereType<AiStripOut>();
    expect(strips.every((s) => !s.complete), isTrue);
    expect(
      [
        for (final o in between)
          if (o is! AiStripOut) _kind(o),
      ],
      ['report error', 'notice monitoring_restart'],
    );
    _expectNotice(notices.single, f.t, 'monitoring_restart', 'software_error');
    expect([starts.length, starts[1].session, starts[1].t], [2, 2, f.t]);
    expect(
      [
        for (final e in run.client.resent[2]!) [e.kind.name, e.value, e.t],
      ],
      [
        ['connected', null, f.t],
        ['status', 16, f.t],
        ['lead', 0, f.t],
      ],
    );
    expect(reports, hasLength(2));
    expect((jsonDecode(reports[0].json) as Map)['patch_qrs_mv'], isNull);
    expect((jsonDecode(reports[1].json) as Map)['patch_qrs_mv'], isNotNull);
    expect(alerts, hasLength(1));
    expect(outs.indexOf(alerts.single), greaterThan(j));
    expect(alerts.single.alert.kind, 'VF/VT');
    expect(alerts.single.alert.t + starts[1].t, closeTo(132.5, 5));
    expect(_kind(outs.last), 'report final');
    expect(AiWorkerClient.running, 0);
  });

  test('E. the loop guard live', () async {
    final events = eventsOf('synthetic/clean');
    final run = await _faultRun(
      bytes,
      events,
      AiFault.exception,
      fromT: 100,
      once: false,
    );
    final outs = run.outputs;
    final starts = outs.whereType<AiSessionStart>().toList();
    final failed = outs.whereType<AiSessionFailed>().toList();
    for (var k = 0; k < failed.length; k++) {
      final after = (failed[k].t - starts[k].t).toStringAsFixed(3);
      // ignore: avoid_print
      print(
        'E: session ${starts[k].session} from ${starts[k].t}: failed at '
        '${failed[k].t} (+$after s)',
      );
    }
    expect(
      [
        for (final o in outs)
          if (o is AiSessionStart ||
              o is AiSessionFailed ||
              o is AiNoticeOut ||
              (o is AiReportOut && o.kind == 'error'))
            _kind(o),
      ],
      [
        'start 1',
        'failed 1 software_error',
        'report error',
        'notice monitoring_restart',
        'start 2',
        'failed 2 software_error',
        'report error',
        'notice monitoring_restart',
        'start 3',
        'failed 3 software_error',
        'report error',
        'notice monitoring_stopped',
      ],
    );
    expect(failed[0].t, inInclusiveRange(100, 102.5));
    for (final k in [1, 2]) {
      expect(starts[k].t, failed[k - 1].t);
      expect(failed[k].t - starts[k].t, greaterThan(5));
      expect(failed[k].t - starts[k].t, lessThanOrEqualTo(12.5));
    }
    final stopped = outs.last as AiNoticeOut;
    _expectNotice(stopped, failed[2].t, 'monitoring_stopped', 'software_error');
    expect(AiWorkerClient.running, 0);
    run.client.send(events.sublist(0, 8)); // nothing
    var stopDone = false;
    unawaited(run.client.stop().then((_) => stopDone = true));
    await Future<void>.delayed(Duration.zero);
    expect(stopDone, isTrue);
  });

  test('F. the watchdog', () async {
    final events = eventsOf('synthetic/clean');
    final hung = _batchOf(events, 100);
    int? runningAfter;
    final run = await _faultRun(
      bytes,
      events,
      AiFault.hang,
      fromT: 100,
      watchdog: const Duration(seconds: 2),
      atBatch: (client, outs, lastT) {
        if (lastT == hung && runningAfter == null) {
          runningAfter = AiWorkerClient.running;
        }
      },
    );
    final outs = run.outputs;
    final f = outs.whereType<AiSessionFailed>().single;
    final i = outs.indexOf(f);
    final waited = (run.arrived[i] - run.sentAt[hung]!) / 1000;
    // ignore: avoid_print
    print(
      'F: failed ${f.cause} at ${f.t} (the hung batch ends at $hung), '
      '${waited.toStringAsFixed(3)} s of wall time after it was sent; '
      'running after the restart $runningAfter',
    );
    expect([f.session, f.cause, f.t], [1, 'no_response', hung]);
    expect(hung, inInclusiveRange(100, 100.3));
    expect(waited, inInclusiveRange(2, 3.5));
    expect(
      outs.whereType<AiReportOut>().where((r) => r.kind == 'error'),
      isEmpty,
    );
    expect(
      [_kind(outs[i + 1]), _kind(outs[i + 2])],
      ['notice monitoring_restart', 'start 2'],
    );
    _expectNotice(
      outs[i + 1] as AiNoticeOut,
      f.t,
      'monitoring_restart',
      'no_response',
    );
    expect((outs[i + 2] as AiSessionStart).t, f.t);
    expect(outs.whereType<AiSessionFailed>(), hasLength(1));
    expect(_kind(outs.last), 'report final');
    expect(runningAfter, 1);
    expect(AiWorkerClient.running, 0);
  });

  test('G. a worker that ends', () async {
    final events = eventsOf('synthetic/clean');
    final dead = _batchOf(events, 100);
    final run = await _faultRun(bytes, events, AiFault.die, fromT: 100);
    final outs = run.outputs;
    final f = outs.whereType<AiSessionFailed>().single;
    final i = outs.indexOf(f);
    // ignore: avoid_print
    print('G: failed ${f.cause} at ${f.t} ("${f.message}"), dead batch $dead');
    expect([f.session, f.cause, f.t], [1, 'worker_ended', dead]);
    expect(
      [_kind(outs[i + 1]), _kind(outs[i + 2])],
      ['notice monitoring_restart', 'start 2'],
    );
    _expectNotice(
      outs[i + 1] as AiNoticeOut,
      f.t,
      'monitoring_restart',
      'worker_ended',
    );
    expect((outs[i + 2] as AiSessionStart).t, f.t);
    expect(_kind(outs.last), 'report final');
    expect(AiWorkerClient.running, 0);
  });
}

/// One run with a fault: batches of 8, each then idle(); [atBatch] after
/// each batch's idle (with the batch's last t); then stop(), and the
/// stream's end. The outputs with the wall time each came (ms), and the
/// wall time each batch was sent, by its last t.
Future<
  ({
    AiWorkerClient client,
    List<AiOutput> outputs,
    List<int> arrived,
    Map<double, int> sentAt,
  })
>
_faultRun(
  AiModelBytes bytes,
  List<AiEvent> events,
  AiFault fault, {
  required double fromT,
  bool once = true,
  Duration watchdog = const Duration(seconds: 10),
  void Function(
    AiWorkerClient client,
    List<(AiOutput, int)> outs,
    double lastT,
  )?
  atBatch,
}) async {
  final wall = Stopwatch()..start();
  final client = await AiWorkerClient.start(bytes, watchdog: watchdog);
  final outs = <(AiOutput, int)>[];
  final done = Completer<void>();
  client.outputs.listen(
    (o) => outs.add((o, wall.elapsedMilliseconds)),
    onDone: done.complete,
  );
  client.injectFault(fault, fromT: fromT, once: once);
  final sentAt = <double, int>{};
  for (var i = 0; i < events.length; i += 8) {
    final batch = events.sublist(i, math.min(i + 8, events.length));
    sentAt[batch.last.t] = wall.elapsedMilliseconds;
    client.send(batch);
    await client.idle();
    atBatch?.call(client, outs, batch.last.t);
  }
  await client.stop();
  await done.future;
  return (
    client: client,
    outputs: [for (final o in outs) o.$1],
    arrived: [for (final o in outs) o.$2],
    sentAt: sentAt,
  );
}

/// The last t of the batch of 8 that holds the first event at or after
/// [t].
double _batchOf(List<AiEvent> events, double t) {
  final k = events.indexWhere((e) => e.t >= t) ~/ 8 * 8;
  return events[math.min(k + 8, events.length) - 1].t;
}

void _expectNotice(AiNoticeOut n, double t, String kind, String cause) {
  final a = n.alert;
  expect([n.t, a.t, a.kind, a.source], [t, t, kind, 'device']);
  expect(a.severity, kind == 'monitoring_stopped' ? 'warning' : 'info');
  expect(
    a.detail,
    kind == 'monitoring_stopped'
        ? AiWorkerClient.stoppedDetail
        : AiWorkerClient.restartDetail,
  );
  expect(a.evidence, {'cause': cause, 'audience': 'patient_and_caregiver'});
}

/// An output's kind in a few words.
String _kind(AiOutput o) => switch (o) {
  AiSessionStart() => 'start ${o.session}',
  AiSessionFailed() => 'failed ${o.session} ${o.cause}',
  AiNoticeOut() => 'notice ${o.alert.kind}',
  AiReportOut() => 'report ${o.kind}',
  AiAlertOut() => 'alert ${o.alert.kind}',
  AiStripOut() => 'strip ${o.request.reason}',
  AiHealthOut() => 'health',
};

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

/// An output as lists and plain values, for [_diff]; mv bit for bit
/// (ai_session_port_test.dart's).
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

/// [v] as lists, maps and plain values.
Object? _canon(Object? v) => switch (v) {
  null || bool() || num() || String() => v,
  List() => [for (final x in v) _canon(x)],
  Map() => {for (final e in v.entries) '${e.key}': _canon(e.value)},
  Alert() => [v.t, v.kind, v.severity, v.source, v.detail, _canon(v.evidence)],
  RecordingRequest() => [v.t, v.start, v.end, v.reason, v.shadowName],
  _ => throw ArgumentError('no plain form for ${v.runtimeType}'),
};

/// The first place where [a] and [b] differ, exactly (NaN to NaN), or null.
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

/// L2b.1: an alert is sent the moment it is made. An AiSession in the
/// test's isolate, with stand-in models, so that an alert and a failure
/// come in the same event: the gate usable (1.0); ShockableNet 1.0 from its
/// window ending at 22.5 s on, 0.0 before (it reads the window's end from
/// the tick under way, AiSignal.nextTick); RhythmNet throws
/// StateError('injected fault'); the rest as golden_v2_feed.dart's
/// stand-in models. The events: connected at 0 s, the leads on (lead 0 at
/// 0 s), then a packet of a flat signal (0 mV) every PacketStream.periodS,
/// as L1.1's test builds them, up to 40 s; the session's stop is not
/// reached.
///
/// Why the 30 s tick: with shockRule (4, 6), the ShockableNet windows
/// ending at 22.5, 25, 27.5 and 30 s are the four positives, so the VF/VT
/// alert comes at the tick ending at 30 s (sample 7,500), its t 30.0.
/// RhythmNet's first window also ends there (7,500 samples), and it runs
/// after ShockableNet in a tick, so it throws in the same tick. No other
/// alert comes before it: the rate engine's first window ends at 40 s.
///
/// Expected (19 December 2026, L2b.1, written before the first run):
///
/// - On 129eb6a, before the fix: the event of the 30 s tick (the packet
///   that lets the tick ending at sample 7,500 run, after the filter's
///   look-ahead; its t printed) throws StateError('injected fault'); no
///   AiAlertOut was sent; the alert (VF/VT, t 30.0) sits in calls.alerts,
///   and its strip request in the decision layer (taken at the test's end,
///   and printed); cutStrips() sends no strip.
/// - After the fix: the same event throws; the AiAlertOut VF/VT, t 30.0,
///   the only alert, was sent before it threw; calls.alerts empty.
///   cutStrips(), as the worker calls it, then sends the alert's strip
///   (reason VF/VT): from sample 0 (30 - 30 s), cut at the timeline's
///   samples, complete false; the decision layer holds no request after it.
///
/// Result (19 December 2026, a macOS computer), as expected. Before the fix
/// (129eb6a): the packet at 34.016 s threw "injected fault" in the tick
/// ending at sample 7,500; no alert sent; VF/VT 30.0 in calls.alerts; the
/// decision layer held its request, VF/VT [0.0, 60.0); cutStrips sent no
/// strip. After the fix: the same packet threw; AiAlertOut VF/VT 30.0 (at
/// 34.0) was sent before it, the only alert; calls.alerts empty; cutStrips
/// sent the VF/VT strip from sample 0, 8,504 samples (the timeline's),
/// complete false; the decision layer held nothing.
void _alertFirstCheck() {
  test('L2b.1: an alert and a failure in the same event', () {
    late final AiSession session;
    final AiModels models = (
      gate: (_) => 1.0,
      beat: (w) => Float32List(w.length * BeatPost.classes.length),
      // the window ends at the tick under way
      shockable: (_) => session.signal.nextTick >= 5625 ? 1.0 : 0.0,
      rhythm: (_) => throw StateError('injected fault'),
      pVt: (_) => 0.5,
      wide: (_) => 0.0,
      comparator: (_) => 0.0,
    );
    final outs = <AiOutput>[];
    session = AiSession(models, outs.add);
    session.connected(0.0);
    session.lead(0, 0.0);
    const p = PacketStream.periodS;
    double? threw;
    int? tick;
    String? message;
    for (var k = 0; (k + 1) * p <= 40.0; k++) {
      final t = (k + 1) * p;
      try {
        session.packet(_flatPacket(100 + k), t);
      } on StateError catch (e) {
        threw = t;
        tick = session.signal.nextTick;
        message = e.message;
        break;
      }
    }
    final atThrow = List.of(outs);
    final kept = List.of(session.calls.alerts);
    session.cutStrips(); // as the worker calls it
    final strips = outs.skip(atThrow.length).whereType<AiStripOut>().toList();
    final held = session.calls.dl.takeRecordingRequests();
    final n = session.signal.timeline.samples;
    final sent = [
      for (final a in atThrow.whereType<AiAlertOut>())
        '${a.alert.kind} ${a.alert.t} at ${a.at}',
    ];
    final inCalls = [for (final a in kept) '${a.alert.kind} ${a.alert.t}'];
    final cut = [
      for (final s in strips)
        '${s.request.reason} [${s.request.start}, ${s.request.end}) from '
            '${s.firstSample}, ${s.mv.length} samples, complete ${s.complete}',
    ];
    final inDl = [for (final r in held) '${r.reason} [${r.start}, ${r.end})'];
    // ignore: avoid_print
    print(
      'L2b.1: threw at the event at $threw s, tick $tick, "$message"; '
      'alerts sent $sent; in calls.alerts $inCalls; strips $cut; held by '
      'the decision layer $inDl; timeline samples $n',
    );
    expect(threw, isNotNull);
    expect([tick, message], [7500, 'injected fault']);
    final alerts = atThrow.whereType<AiAlertOut>().toList();
    expect(
      [for (final a in alerts) '${a.alert.kind} ${a.alert.t}'],
      ['VF/VT 30.0'],
    );
    expect(kept, isEmpty);
    expect(strips, hasLength(1));
    final st = strips.single;
    expect(
      [st.request.reason, st.firstSample, st.mv.length, st.complete],
      ['VF/VT', 0, n, false],
    );
    expect(held, isEmpty);
  });
}

/// One packet, sequence [seq], every sample 0 (trim_port_test.dart's, from
/// golden_v2_suite.dart's _pkt).
Uint8List _flatPacket(int seq) {
  final b = ByteData(DeviceConfig.expectedPacketBytes);
  b.setUint16(0, seq % PacketStream.sequenceMod, Endian.little);
  return b.buffer.asUint8List();
}
