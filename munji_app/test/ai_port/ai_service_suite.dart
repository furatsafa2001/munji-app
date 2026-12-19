import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/ai/ai_session.dart';
import 'package:munji_app/ai/ai_signal.dart' show AiModels;
import 'package:munji_app/ai/ai_worker.dart';
import 'package:munji_app/ai/decision_layer.dart' show Alert, RecordingRequest;
import 'package:munji_app/services/ai_service.dart';
import 'package:munji_app/services/real_device_service.dart'
    show BleEventSink, BleEventSource;

import 'golden_test_timeout.dart' show goldenTestTimeout;
import 'golden_v2_feed.dart' show GoldenEvent, goldenEventList;

/// L3: what the computer's test (ai_service_port_test.dart) and the phone's
/// (integration_test/ai_service_device_test.dart) share: a fake device
/// source, the service's two timers driven by the test, and C, the version
/// 2 golden file's cases through AiService.

/// A test's device source: it calls each sink with the events it is given,
/// as RealMunjiDeviceService does.
class FakeBleSource implements BleEventSource {
  final List<BleEventSink> sinks = [];

  @override
  void addSink(BleEventSink sink) => sinks.add(sink);

  @override
  void removeSink(BleEventSink sink) => sinks.remove(sink);

  /// A golden Bluetooth event (not a clock) to each sink.
  void event(GoldenEvent e) {
    for (final s in List.of(sinks)) {
      switch (e.kind) {
        case 'packet':
          s.packet(e.value as Uint8List);
        case 'status':
          s.status(e.value as int);
        case 'lead':
          s.lead(e.value as int);
        case 'connected':
          s.connected();
        case 'disconnected':
          s.disconnected();
        default:
          throw ArgumentError('not a Bluetooth event: ${e.kind}');
      }
    }
  }
}

/// The service's two timers, as a test drives them: made by [call] (the
/// service's periodic), fired by [fire].
class FakeTimers {
  final Map<Duration, FakeTimer> made = {};

  Timer call(Duration period, void Function(Timer timer) tick) =>
      made[period] = FakeTimer(tick);

  void fire(Duration period) => made[period]!.fire();
}

/// One timer of [FakeTimers]; a cancelled one does nothing when fired.
class FakeTimer implements Timer {
  FakeTimer(this._tick);

  final void Function(Timer timer) _tick;
  bool cancelled = false;
  int _fired = 0;

  void fire() {
    if (cancelled) return;
    _fired++;
    _tick(this);
  }

  @override
  void cancel() => cancelled = true;

  @override
  bool get isActive => !cancelled;

  @override
  int get tick => _fired;
}

/// A case's events, as golden_v2_feed.dart lists them.
List<GoldenEvent> caseEvents(Map<String, dynamic> c) {
  final input = c['input'] as Map<String, dynamic>;
  return goldenEventList(
    base64.decode(input['packets_b64'] as String),
    input['arrivals'] as List,
    input['events'] as List,
  );
}

/// A golden event as AiEvent.
AiEvent aiEventOf(GoldenEvent e) => switch (e.kind) {
  'packet' => AiEvent.packet(e.value as Uint8List, e.t),
  'lead' => AiEvent.lead(e.value as int, e.t),
  'status' => AiEvent.status(e.value as int, e.t),
  'connected' => AiEvent.connected(e.t),
  'disconnected' => AiEvent.disconnected(e.t),
  'clock' => AiEvent.clock(e.t),
  _ => throw ArgumentError('event ${e.kind}'),
};

/// The reference: the events into an AiSession in this isolate, as L2b's C
/// runs it, then its stop(); for each alert, the t of the event that made
/// it (at stop(): the last event's).
({List<AiOutput> outs, List<double> madeAt}) sessionRun(
  AiModels models,
  List<GoldenEvent> events,
) {
  final outs = <AiOutput>[];
  final madeAt = <double>[];
  var t = 0.0;
  final s = AiSession(models, (o) {
    outs.add(o);
    if (o is AiAlertOut) madeAt.add(t);
  });
  for (final e in events) {
    t = e.t;
    s.event(aiEventOf(e));
  }
  s.stop();
  return (outs: outs, madeAt: madeAt);
}

/// The events through an AiService: a fake device source calls the sink
/// with each one, the injected clock returning its t; the 0.5 s callback is
/// fired at the golden's clock events, the 250 ms one after every 8 events;
/// then stop(). Every output, and the service.
Future<({List<AiOutput> outs, AiService service})> serviceRun(
  AiModelBytes bytes,
  List<GoldenEvent> events,
  DateTime wall,
) async {
  final source = FakeBleSource();
  final timers = FakeTimers();
  var now = 0.0;
  final service = await AiService.start(
    source,
    bytes: bytes,
    clock: () => now,
    wall: () => wall,
    periodic: timers.call,
  );
  final outs = service.outputs.toList();
  for (var i = 0; i < events.length; i++) {
    final e = events[i];
    now = e.t;
    if (e.kind == 'clock') {
      timers.fire(AiService.clockEvery);
    } else {
      source.event(e);
    }
    if ((i + 1) % 8 == 0) timers.fire(AiService.flushEvery);
  }
  await service.stop();
  return (outs: await outs, service: service);
}

/// C: each case of [golden] through AiService ([serviceRun]) against the
/// same events in this isolate's AiSession ([sessionRun]), every output
/// equal, serviceT too; AiSessionStart(1, the first event's t) at the head;
/// no failure, no notice; each alert's serviceT within 0.004 s of the t of
/// the event that made it, and its wallOf the start's wall time plus it.
/// Then the totals, and [out] written: each case's alerts (kind, t, at)
/// and final report, for the phone's run to be compared with the
/// computer's.
void serviceCaseTests(Map golden, File out) {
  late AiModelBytes bytes;
  late AiBuiltModels built;
  setUpAll(() async {
    bytes = await AiModelBytes.fromAssets();
    built = bytes.build();
  });
  tearDownAll(() => built.close());

  final cases = (golden['cases'] as List).cast<Map<String, dynamic>>();
  final wall = DateTime.utc(2026, 12, 19, 8);
  final summary = <String, Object?>{};
  final totals = <String, int>{};
  var worst = 0.0;
  for (final c in cases) {
    final name = c['name'] as String;
    test(name, timeout: goldenTestTimeout, () async {
      final events = caseEvents(c);
      final ref = sessionRun(built.models, events);
      final run = await serviceRun(bytes, events, wall);
      final got = run.outs;
      expect(canonOut(got.first), canonOut(AiSessionStart(1, events[0].t)));
      expect(
        diffOf(
          [for (final o in got.skip(1)) canonOut(o)],
          [for (final o in ref.outs) canonOut(o)],
        ),
        isNull,
      );
      expect(got.whereType<AiSessionFailed>(), isEmpty);
      expect(got.whereType<AiNoticeOut>(), isEmpty);
      final alerts = got.whereType<AiAlertOut>().toList();
      expect(alerts, hasLength(ref.madeAt.length));
      for (var i = 0; i < alerts.length; i++) {
        final st = alerts[i].serviceT!;
        final d = (st - ref.madeAt[i]).abs();
        worst = math.max(worst, d);
        expect(d, lessThanOrEqualTo(0.004), reason: 'alert $i');
        expect(
          run.service.wallOf(st),
          wall.add(Duration(microseconds: (st * 1e6).round())),
        );
      }
      void count(String k, int n) => totals[k] = (totals[k] ?? 0) + n;
      count('alerts', alerts.length);
      count('strips', got.whereType<AiStripOut>().length);
      count('health', got.whereType<AiHealthOut>().length);
      count(
        'periodic',
        got.whereType<AiReportOut>().where((r) => r.kind == 'periodic').length,
      );
      final last = got.last as AiReportOut;
      expect(last.kind, 'final');
      summary[name] = {
        'alerts': [
          for (final a in alerts) [a.alert.kind, a.alert.t, a.at],
        ],
        'final': last.json,
      };
      expect(AiWorkerClient.running, 0);
    });
  }

  test('C totals', () {
    // ignore: avoid_print
    print(
      'C: ${summary.length} cases, $totals; the largest |serviceT - the t '
      'of the event that made the alert|: $worst s',
    );
    expect(totals, {'alerts': 25, 'strips': 26, 'health': 778, 'periodic': 21});
    out.parent.createSync(recursive: true);
    out.writeAsStringSync(jsonEncode({'cases': summary}));
    // ignore: avoid_print
    print('wrote ${out.path}');
  });
}

/// An output as lists and plain values, for [diffOf]; mv bit for bit
/// (ai_restart_port_test.dart's, with serviceT).
List<Object?> canonOut(AiOutput o) => switch (o) {
  AiAlertOut() => ['alert', canonOf(o.alert), o.at, o.serviceT],
  AiStripOut() => [
    'strip',
    canonOf(o.request),
    o.firstSample,
    _bits(o.mv),
    o.flags.toList(),
    o.complete,
    o.serviceT,
  ],
  AiHealthOut() => [
    'health',
    o.at,
    o.samples,
    o.now,
    o.nextTick,
    o.heldSamples,
    o.capacity,
    canonOf(o.counts),
    o.serviceT,
  ],
  AiReportOut() => ['report', o.kind, o.at, o.json, o.serviceT],
  AiSessionStart() => ['start', o.session, o.t],
  AiSessionFailed() => [
    'failed',
    o.session,
    o.t,
    o.cause,
    o.message,
    o.stack,
    canonOf(o.state),
  ],
  AiNoticeOut() => ['notice', canonOf(o.alert), o.t],
};

/// Each value's bits; NaN as 'NaN' (NaN with NaN).
List<Object> _bits(Float64List mv) {
  final bits = Int64List.sublistView(Float64List.fromList(mv));
  return [for (var i = 0; i < mv.length; i++) mv[i].isNaN ? 'NaN' : bits[i]];
}

/// [v] as lists, maps and plain values.
Object? canonOf(Object? v) => switch (v) {
  null || bool() || num() || String() => v,
  List() => [for (final x in v) canonOf(x)],
  Map() => {for (final e in v.entries) '${e.key}': canonOf(e.value)},
  Alert() => [v.t, v.kind, v.severity, v.source, v.detail, canonOf(v.evidence)],
  RecordingRequest() => [v.t, v.start, v.end, v.reason, v.shadowName],
  _ => throw ArgumentError('no plain form for ${v.runtimeType}'),
};

/// The first place where [a] and [b] differ, exactly (NaN to NaN), or null.
String? diffOf(Object? a, Object? b, [String at = '']) {
  if (a is double && b is double) {
    return a == b || (a.isNaN && b.isNaN) ? null : '$at: $a, then $b';
  }
  if (a is List && b is List) {
    if (a.length != b.length) {
      return '$at: ${a.length} items, then ${b.length}';
    }
    for (var i = 0; i < a.length; i++) {
      final d = diffOf(a[i], b[i], '$at[$i]');
      if (d != null) return d;
    }
    return null;
  }
  if (a is Map && b is Map) {
    if (a.length != b.length || !a.keys.every(b.containsKey)) {
      return '$at: keys ${a.keys.toList()}, then ${b.keys.toList()}';
    }
    for (final k in a.keys) {
      final d = diffOf(a[k], b[k], '$at.$k');
      if (d != null) return d;
    }
    return null;
  }
  if (a.runtimeType != b.runtimeType || a != b) return '$at: $a, then $b';
  return null;
}

/// F2: synthetic/vf through AiService in real time, with its own Stopwatch
/// and timers: each Bluetooth event of the case (its clock events are the
/// service's own) given to the sink at its golden arrival time from the
/// start, by a timer; then stop(). One VF/VT alert, its t 132.5 s and its
/// serviceT within 1 s of 136.5 s (its at on the computer); 30 health
/// outputs; no AiSessionFailed; its strip, complete. Printed: each batch's
/// time from sent to acked, median and p95 (linear, numpy's default).
void realTimeTest(Map golden) {
  test('F2. real time: synthetic/vf', () async {
    final c = (golden['cases'] as List).cast<Map<String, dynamic>>().firstWhere(
      (c) => c['name'] == 'synthetic/vf',
    );
    final events = [
      for (final e in caseEvents(c))
        if (e.kind != 'clock') e,
    ];
    final source = FakeBleSource();
    final service = await AiService.start(source);
    final acks = <double>[];
    service.client.onAck = (d) => acks.add(d.inMicroseconds / 1000);
    var batches = 0;
    service.onBatch = (_) => batches++;
    final outs = service.outputs.toList();
    final watch = Stopwatch()..start();
    var behind = 0.0; // the feed's largest delay after an arrival time
    for (final e in events) {
      final wait = e.t - watch.elapsedMicroseconds / 1e6;
      if (wait > 0) {
        await Future<void>.delayed(Duration(microseconds: (wait * 1e6).ceil()));
      }
      behind = math.max(behind, watch.elapsedMicroseconds / 1e6 - e.t);
      source.event(e);
    }
    await service.stop();
    final got = await outs;
    final alerts = got.whereType<AiAlertOut>().toList();
    final strips = got.whereType<AiStripOut>().toList();
    final health = got.whereType<AiHealthOut>().length;
    final failed = got.whereType<AiSessionFailed>().toList();
    acks.sort();
    final told = [
      for (final a in alerts)
        '${a.alert.kind} t ${a.alert.t} at ${a.at} serviceT ${a.serviceT}',
    ];
    final cut = [for (final s in strips) '${s.request.reason} ${s.complete}'];
    String ms(double v) => v.toStringAsFixed(2);
    // ignore: avoid_print
    print(
      'F2: ${events.length} events in ${watch.elapsedMilliseconds / 1000} s '
      '(the feed at most ${(behind * 1000).toStringAsFixed(1)} ms late); '
      'alerts $told; strips (complete) $cut; health $health; failed '
      '${failed.length}; $batches batches; sent to acked: median '
      '${ms(_percentile(acks, 0.5))} ms, p95 ${ms(_percentile(acks, 0.95))} '
      'ms, max ${ms(acks.last)} ms (${acks.length} acks)',
    );
    expect(
      [for (final a in alerts) '${a.alert.kind} ${a.alert.t}'],
      ['VF/VT 132.5'],
    );
    expect((alerts.single.serviceT! - 136.5).abs(), lessThanOrEqualTo(1.0));
    expect(health, 30);
    expect(failed, isEmpty);
    expect(
      [for (final s in strips) '${s.request.reason} ${s.complete}'],
      ['VF/VT true'],
    );
    expect(AiWorkerClient.running, 0);
  }, timeout: const Timeout(Duration(minutes: 15)));
}

/// The [q] quantile of [sorted], linear between the two nearest (numpy's
/// default).
double _percentile(List<double> sorted, double q) {
  final at = (sorted.length - 1) * q;
  final i = at.floor();
  if (i + 1 >= sorted.length) return sorted.last;
  return sorted[i] + (sorted[i + 1] - sorted[i]) * (at - i);
}
