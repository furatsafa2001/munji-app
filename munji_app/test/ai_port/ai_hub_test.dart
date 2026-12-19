import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/ai/ai_session.dart';
import 'package:munji_app/ai/ai_worker.dart';
import 'package:munji_app/ai/decision_layer.dart' show Alert;
import 'package:munji_app/services/ai_service.dart';

import 'ai_service_suite.dart' show FakeBleSource, FakeTimers, caseEvents;

/// L3.1: AiHub, one fixed stream of the AI's outputs for the app's whole
/// life (MunjiDevice.aiOutputs): single-subscription, never closed, each
/// output with its wall time ([AiReceived]); while nobody listens, health
/// is dropped and every other output kept.
///
///   flutter test test/ai_port/ai_hub_test.dart
///
/// MUNJI_GOLDEN_V2  the golden file (default: munji-ai beside this
///                  repository's folder); missing: H7 is skipped.
///
/// base = 2026-12-19 08:00 UTC; wallOf(t) = base + t (to the microsecond);
/// the sources are plain `StreamController<AiOutput>`s.
///
/// Expected (19 December 2026, L3.1, written before the first run):
///
/// H1. Before any listener, to one source: AiSessionStart(1, 0.0), a
///   health (serviceT 1.0), an alert (serviceT 2.0), a health (serviceT
///   2.5), a periodic report (serviceT 3.0); then the listener: 3 items, in
///   this order: the start (base + 0 s), the alert (base + 2 s), the report
///   (base + 3 s); droppedHealth 2.
/// H2. The listener first, then a health (serviceT 4.0): 1 item, the
///   health, base + 4 s; droppedHealth 0.
/// H3. The listener; source 1: start(1, 0.0), alert (serviceT 1.0), then
///   closed, its attach awaited; source 2, attached after: start(1, 10.0),
///   alert (serviceT 11.0), closed: 4 items in that order, base + 0, 1, 10
///   and 11 s; the hub's stream has not called onDone.
/// H4. stream.listen twice: the second throws StateError.
/// H5. AiSessionFailed (t 61.504) and AiNoticeOut (t 61.504) through the
///   hub: both base + 61.504 s, to the microsecond.
/// H6. attach's future: not complete while the source is open; complete
///   after it closes.
/// H7. A real AiService on synthetic/vf (L3's F2 case), driven as
///   ai_service_suite.dart's serviceRun drives it (the injected clock at
///   each event's t, the 250 ms timer after every 8 events), the hub
///   attached right after AiService.start; the hub's listener only after
///   service.stop() has returned and the attach has completed: the hub's
///   items, as outputs, are the outputs collected from service.outputs, in
///   the same order, with every AiHealthOut left out; droppedHealth the
///   number of AiHealthOut there; among them exactly one AiAlertOut, VF/VT,
///   t 132.5, its wall wallOf(serviceT); one AiStripOut, complete; the last
///   item the final AiReportOut, its wall wallOf(serviceT).
/// H8. The project owner's decision (19 December 2026, before the first
///   run): a report with no serviceT (made before its session's first
///   packet) is not a bug. To one source, the listener first:
///   AiSessionStart(1, 5.0), then AiReportOut 'snapshot' with serviceT
///   null: its wall base + 5 s (the last time), no assert. A new source
///   whose first output is AiReportOut 'final' with serviceT null: wallOf(0),
///   base.
///
/// Result (19 December 2026, a macOS computer): as expected, the 8 tests
/// passed on the first run. H7: 35 outputs from service.outputs, 5 items
/// from the hub (the start, the alert, the strip, the periodic and the
/// final report), 30 health dropped (droppedHealth 30); the alert VF/VT, t
/// 132.5, serviceT 136.512, wall 08:02:16.512; the final report's wall
/// 08:05:00.000.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized(); // rootBundle, for H7

  final base = DateTime.utc(2026, 12, 19, 8);
  DateTime wallOf(double t) =>
      base.add(Duration(microseconds: (t * 1e6).round()));
  DateTime at(double s) => wallOf(s);

  test('H1. before any listener', () async {
    final hub = AiHub();
    final source = StreamController<AiOutput>();
    hub.attach(source.stream, wallOf);
    source
      ..add(const AiSessionStart(1, 0.0))
      ..add(_health(1.0))
      ..add(_alert(2.0))
      ..add(_health(2.5))
      ..add(_report('periodic', 3.0));
    await pumpEventQueue(); // the hub has them, with nobody listening
    final items = <AiReceived>[];
    hub.stream.listen(items.add);
    await pumpEventQueue();
    expect(
      [for (final i in items) _kind(i.output)],
      ['start', 'alert', 'report'],
    );
    expect([for (final i in items) i.wall], [at(0), at(2), at(3)]);
    expect(hub.droppedHealth, 2);
  });

  test('H2. the listener first', () async {
    final hub = AiHub();
    final items = <AiReceived>[];
    hub.stream.listen(items.add);
    final source = StreamController<AiOutput>();
    hub.attach(source.stream, wallOf);
    source.add(_health(4.0));
    await pumpEventQueue();
    expect([for (final i in items) _kind(i.output)], ['health']);
    expect(items.single.wall, at(4));
    expect(hub.droppedHealth, 0);
  });

  test('H3. two sources, one after the other', () async {
    final hub = AiHub();
    final items = <AiReceived>[];
    var done = false;
    hub.stream.listen(items.add, onDone: () => done = true);
    final one = StreamController<AiOutput>();
    final first = hub.attach(one.stream, wallOf);
    one
      ..add(const AiSessionStart(1, 0.0))
      ..add(_alert(1.0));
    await one.close();
    await first;
    final two = StreamController<AiOutput>();
    final second = hub.attach(two.stream, wallOf);
    two
      ..add(const AiSessionStart(1, 10.0))
      ..add(_alert(11.0));
    await two.close();
    await second;
    await pumpEventQueue();
    expect(
      [for (final i in items) _kind(i.output)],
      ['start', 'alert', 'start', 'alert'],
    );
    expect([for (final i in items) i.wall], [at(0), at(1), at(10), at(11)]);
    expect(done, isFalse);
  });

  test('H4. one listener only', () {
    final hub = AiHub();
    hub.stream.listen((_) {});
    expect(() => hub.stream.listen((_) {}), throwsStateError);
  });

  test('H5. a failure and a notice', () async {
    final hub = AiHub();
    final items = <AiReceived>[];
    hub.stream.listen(items.add);
    final source = StreamController<AiOutput>();
    hub.attach(source.stream, wallOf);
    source
      ..add(const AiSessionFailed(1, 61.504, 'software_error', 'm', 's', {}))
      ..add(
        AiNoticeOut(
          Alert(61.504, 'monitoring_restart', 'info', 'device'),
          61.504,
        ),
      );
    await pumpEventQueue();
    expect([for (final i in items) _kind(i.output)], ['failed', 'notice']);
    final want = DateTime.utc(2026, 12, 19, 8, 1, 1, 504);
    expect([for (final i in items) i.wall], [want, want]);
  });

  test('H6. attach completes when its source closes', () async {
    final hub = AiHub();
    final source = StreamController<AiOutput>();
    var complete = false;
    hub.attach(source.stream, wallOf).then((_) => complete = true);
    source.add(const AiSessionStart(1, 0.0));
    await pumpEventQueue();
    expect(complete, isFalse);
    await source.close();
    await pumpEventQueue();
    expect(complete, isTrue);
  });

  test('H8. a report with no serviceT', () async {
    final hub = AiHub();
    final items = <AiReceived>[];
    hub.stream.listen(items.add);
    final one = StreamController<AiOutput>();
    hub.attach(one.stream, wallOf);
    one
      ..add(const AiSessionStart(1, 5.0))
      ..add(_report('snapshot', null));
    await pumpEventQueue();
    final two = StreamController<AiOutput>();
    hub.attach(two.stream, wallOf);
    two.add(_report('final', null));
    await pumpEventQueue();
    expect(
      [for (final i in items) _kind(i.output)],
      ['start', 'report', 'report'],
    );
    expect([for (final i in items) i.wall], [at(5), at(5), base]);
  });

  final v2File = File(
    Platform.environment['MUNJI_GOLDEN_V2'] ??
        '../../../munji-ai/exports/app_reference_golden_v2.json',
  );
  test(
    'H7. a real AiService on synthetic/vf',
    skip: v2File.existsSync()
        ? false
        : 'no golden file at ${v2File.path} (set MUNJI_GOLDEN_V2)',
    () async {
      final golden = jsonDecode(v2File.readAsStringSync()) as Map;
      final c = (golden['cases'] as List)
          .cast<Map<String, dynamic>>()
          .firstWhere((c) => c['name'] == 'synthetic/vf');
      final events = caseEvents(c);
      final bytes = await AiModelBytes.fromAssets();
      final source = FakeBleSource();
      final timers = FakeTimers();
      var now = 0.0;
      final service = await AiService.start(
        source,
        bytes: bytes,
        clock: () => now,
        wall: () => base,
        periodic: timers.call,
      );
      final hub = AiHub();
      final attached = hub.attach(service.outputs, service.wallOf);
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
      final direct = await outs;
      await attached;
      final items = <AiReceived>[];
      hub.stream.listen(items.add);
      await pumpEventQueue();

      final health = direct.whereType<AiHealthOut>().length;
      expect(
        [for (final i in items) i.output],
        orderedEquals([
          for (final o in direct)
            if (o is! AiHealthOut) o,
        ]),
      );
      expect(hub.droppedHealth, health);
      final alerts = [
        for (final i in items)
          if (i.output is AiAlertOut) i,
      ];
      expect(alerts, hasLength(1));
      final alert = alerts.single.output as AiAlertOut;
      expect([alert.alert.kind, alert.alert.t], ['VF/VT', 132.5]);
      expect(alerts.single.wall, wallOf(alert.serviceT!));
      final strips = [
        for (final i in items)
          if (i.output case final AiStripOut s) s,
      ];
      expect([for (final s in strips) s.complete], [true]);
      final last = items.last.output;
      expect(last, isA<AiReportOut>());
      expect((last as AiReportOut).kind, 'final');
      expect(items.last.wall, wallOf(last.serviceT!));
      // ignore: avoid_print
      print(
        'H7: ${direct.length} outputs, ${items.length} items, $health '
        'health dropped (droppedHealth ${hub.droppedHealth}); alert '
        '${alert.alert.kind} t ${alert.alert.t} serviceT ${alert.serviceT} '
        'wall ${alerts.single.wall.toIso8601String()}; final report wall '
        '${items.last.wall.toIso8601String()}',
      );
      expect(AiWorkerClient.running, 0);
    },
  );
}

String _kind(AiOutput o) => switch (o) {
  AiSessionStart() => 'start',
  AiSessionFailed() => 'failed',
  AiNoticeOut() => 'notice',
  AiReportOut() => 'report',
  AiAlertOut() => 'alert',
  AiStripOut() => 'strip',
  AiHealthOut() => 'health',
};

AiHealthOut _health(double serviceT) =>
    AiHealthOut(serviceT, 0, 0, 0, 0, 0, const {}, serviceT: serviceT);

AiAlertOut _alert(double serviceT) => AiAlertOut(
  Alert(serviceT, 'VF/VT', 'critical', 'ai'),
  serviceT,
  serviceT: serviceT,
);

AiReportOut _report(String kind, double? serviceT) =>
    AiReportOut(kind, serviceT ?? 0, '{}', serviceT: serviceT);
