import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/ai/ai_session.dart';
import 'package:munji_app/ai/ai_worker.dart';
import 'package:munji_app/ai/packet_stream.dart' show PacketStream;
import 'package:munji_app/services/ai_service.dart';
import 'package:munji_app/services/device_config.dart';

import 'ai_service_suite.dart';

/// L3: the AI service on the patch's Bluetooth (AiService): the events of
/// a device source (BleEventSource) on one clock, in batches to the worker
/// (AiWorkerClient), a report when the app leaves the foreground, and
/// serviceT, the service time, on the outputs. The models from their bytes
/// (the app's assets); a fake device source; the clock and the two timers
/// injected and driven by the test.
///
///   flutter test test/ai_port/ai_service_port_test.dart
///
/// MUNJI_GOLDEN_V2     the golden file (default: munji-ai beside this
///                     repository's folder); missing: C is skipped.
/// MUNJI_SERVICE_OUT   C's alerts and final reports, for the phone's run
///                     (default build/ai_port/ai_service.json).
///
/// Expected (19 December 2026, L3, written before the first run):
///
/// B. The batches (flat packets, t from the injected clock, 0.032 s
///   apart): 10 packets, then a lead byte: one batch at once, [10 packets,
///   lead]; then 5 packets and the 250 ms timer: a second batch, [5
///   packets]; the 250 ms timer again with no event: no batch. Then 3
///   packets, the 0.5 s timer, 3 packets, the 0.5 s timer, the 250 ms
///   timer: one batch [3 packets, clock, 3 packets, clock], each clock's t
///   the clock's then, the t's in order. After stop(): no batch (the
///   timers fired and the sink called), both timers cancelled, the sink
///   removed from the device source; stop() again completes.
/// C. The 26 v2 cases through AiService (ai_service_suite.dart's
///   serviceCaseTests): every output equal to the same events in an
///   AiSession of the test's isolate, serviceT too (L2b's C, with
///   serviceT); AiSessionStart(1, the first event's t) at the head; no
///   AiSessionFailed, no notice; in all, 25 alerts, 26 strips, 21 periodic
///   reports and 778 health. Each alert's serviceT within 0.004 s (one
///   sample) of the t of the event that made it (an alert made in stop():
///   the last event's t); the largest printed. wallOf of each: the start's
///   wall time plus its serviceT.
/// D. The lifecycle (through WidgetsBinding): 10 packets; inactive, hidden,
///   paused: one AiReportOut 'snapshot', at 0.32 s (80 samples) and
///   serviceT the last packet's t (10 x 0.032 s); 10 packets; resumed:
///   none; 10 packets; paused: one, at 0.96 s (240 samples), serviceT 30 x
///   0.032 s. So two in all, then the final report.
///
/// The project owner's decision (19 December 2026, before the first run):
/// an alert's serviceT is AiTimeline.tOf of the timeline's now when it is
/// made, not of its at, which the filter can put up to 7 samples before
/// now (measured on the 26 cases: 11 of the 25 alerts 0.008 to 0.024 s
/// before the t of the event that made them).
///
/// Result (19 December 2026, munji_ai 4da96f1, a macOS computer): as
/// expected, the 29 tests passed on the first run. B: batches of 11, 5 and
/// 8 events. C: 25 alerts, 26 strips, 21 periodic reports and 778 health;
/// the largest |serviceT - the t of the event that made the alert| 2.8e-14
/// s (every alert's to the float). D: snapshots at 0.32 and 0.96 s, then
/// the final report.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized(); // rootBundle, the observer

  late AiModelBytes bytes;
  setUpAll(() async => bytes = await AiModelBytes.fromAssets());

  test('B. the batches', () async {
    final source = FakeBleSource();
    final timers = FakeTimers();
    var now = 0.0;
    final service = await AiService.start(
      source,
      bytes: bytes,
      clock: () => now,
      periodic: timers.call,
    );
    final batches = <List<AiEvent>>[];
    service.onBatch = batches.add;
    final outs = service.outputs.toList();
    var seq = 0;
    void packets(int n) {
      for (var i = 0; i < n; i++) {
        now = ++seq * PacketStream.periodS;
        service.packet(_flatPacket(seq));
      }
    }

    String kinds(List<AiEvent> b) => [for (final e in b) e.kind.name].join(' ');
    expect(source.sinks, [service]);
    packets(10);
    now += 0.001;
    source.sinks.single.lead(0);
    expect(batches, hasLength(1)); // at once
    packets(5);
    timers.fire(AiService.flushEvery);
    timers.fire(AiService.flushEvery); // no event: no batch
    expect(
      [for (final b in batches) kinds(b)],
      ['${'packet ' * 10}lead', ('packet ' * 5).trim()],
    );
    packets(3);
    timers.fire(AiService.clockEvery);
    final clock1 = now;
    packets(3);
    timers.fire(AiService.clockEvery);
    final clock2 = now;
    timers.fire(AiService.flushEvery);
    expect(batches, hasLength(3));
    final b3 = batches[2];
    expect(kinds(b3), 'packet packet packet clock packet packet packet clock');
    expect([b3[3].t, b3[7].t], [clock1, clock2]);
    final ts = [for (final b in batches) ...b.map((e) => e.t)];
    for (var i = 1; i < ts.length; i++) {
      expect(ts[i], greaterThanOrEqualTo(ts[i - 1]));
    }

    await service.stop();
    timers.fire(AiService.flushEvery);
    timers.fire(AiService.clockEvery);
    service.packet(_flatPacket(++seq));
    service.lead(0);
    expect(batches, hasLength(3));
    expect([for (final t in timers.made.values) t.cancelled], [true, true]);
    expect(source.sinks, isEmpty);
    await service.stop(); // safe twice
    await outs;
    expect(AiWorkerClient.running, 0);
    // ignore: avoid_print
    print('B: ${[for (final b in batches) b.length]} events per batch');
  });

  final v2File = File(
    Platform.environment['MUNJI_GOLDEN_V2'] ??
        '../../../munji-ai/exports/app_reference_golden_v2.json',
  );
  if (v2File.existsSync()) {
    group('C. the 26 cases through AiService', () {
      serviceCaseTests(
        jsonDecode(v2File.readAsStringSync()) as Map,
        File(
          Platform.environment['MUNJI_SERVICE_OUT'] ??
              'build/ai_port/ai_service.json',
        ),
      );
    });
  } else {
    test(
      'C. the 26 cases through AiService',
      () {},
      skip: 'no golden file at ${v2File.path} (set MUNJI_GOLDEN_V2)',
    );
  }

  test('D. the lifecycle', () async {
    final source = FakeBleSource();
    final timers = FakeTimers();
    var now = 0.0;
    final service = await AiService.start(
      source,
      bytes: bytes,
      clock: () => now,
      periodic: timers.call,
    );
    final outs = service.outputs.toList();
    var seq = 0;
    void packets(int n) {
      for (var i = 0; i < n; i++) {
        now = ++seq * PacketStream.periodS;
        source.sinks.single.packet(_flatPacket(seq));
      }
      timers.fire(AiService.flushEvery);
    }

    void app(List<AppLifecycleState> states) {
      for (final s in states) {
        WidgetsBinding.instance.handleAppLifecycleStateChanged(s);
      }
    }

    packets(10);
    app([
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
    ]);
    packets(10);
    app([AppLifecycleState.resumed]);
    packets(10);
    app([AppLifecycleState.paused]);
    await service.stop();
    final got = await outs;
    final reports = got.whereType<AiReportOut>().toList();
    final snaps = [
      for (final r in reports)
        if (r.kind == 'snapshot') [r.at, r.serviceT],
    ];
    // ignore: avoid_print
    print('D: reports ${[for (final r in reports) '${r.kind} ${r.at}']}');
    expect(snaps, [
      [0.32, 10 * PacketStream.periodS], // the last packet's t
      [0.96, 30 * PacketStream.periodS],
    ]);
    expect(reports.last.kind, 'final');
    expect(got.last, same(reports.last));
  });
}

/// One packet, sequence [seq], every sample 0 (trim_port_test.dart's).
Uint8List _flatPacket(int seq) {
  final b = ByteData(DeviceConfig.expectedPacketBytes);
  b.setUint16(0, seq % PacketStream.sequenceMod, Endian.little);
  return b.buffer.asUint8List();
}
