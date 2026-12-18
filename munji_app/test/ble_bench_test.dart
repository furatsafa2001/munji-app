import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/ai/ble_bench.dart';
import 'package:munji_app/ai/packet_stream.dart';
import 'package:munji_app/services/device_config.dart';

/// The bench numbers of the live readings screen ([BleBench]) on a fake
/// clock: what the engineer should read at the bench, beside what the app's
/// old counter (droppedPackets) gives in the same case.
void main() {
  const p = PacketStream.periodS;
  const streaming = 1 << PacketStream.streamingBit;

  test('60 s at 31.25 packets/s, one packet lost and one sent twice', () {
    final c = _FakeClocks();
    final b = c.bench();
    final old = _OldCounter();
    b.connected();
    old.connected();
    b.lead(0);
    b.status(streaming);
    for (var k = 0; k <= 1875; k++) {
      c.now = k * p;
      if (k == 900) continue; // lost
      b.packet(_pkt(100 + k));
      old.packet(100 + k);
      if (k == 1000) {
        c.now = k * p + 0.001; // the same packet again
        b.packet(_pkt(100 + k));
        old.packet(100 + k);
      }
    }
    _report('60 s', b, old);
    expect(b.deviceRate!.toStringAsFixed(3), '31.250');
    expect(b.deviceRateWall!.toStringAsFixed(3), '31.250');
    expect(b.lostPackets, 1);
    expect(b.duplicates, 1);
    expect(b.gaps, 1);
    expect(b.newMeasurements, 0);
    expect(b.packets, 1875);
    expect(b.refused, 0);
    expect(b.lastGaps.length, 1);
    expect(b.lastGaps.first.packets, 1);
    expect(b.lastGaps.first.cause, GapCause.bluetooth);
    expect(b.sinceResetSeconds, closeTo(60.0, 1e-9));
    expect(b.sinceResetWallSeconds, closeTo(60.0, 1e-6));
  });

  test(
    'the patch switched on again (the sequence from 0): a new measurement',
    () {
      final c = _FakeClocks();
      final b = c.bench();
      final old = _OldCounter();
      final noReconnect = _OldCounter();
      b.connected();
      old.connected();
      noReconnect.connected();
      b.lead(0);
      for (var k = 0; k <= 312; k++) {
        c.now = k * p;
        b.packet(_pkt(100 + k));
        old.packet(100 + k);
        noReconnect.packet(100 + k);
      }
      final lastT = c.now;
      // the patch restarts: the link drops, and comes back
      c.now = 10.0;
      b.disconnected();
      c.now = 15.0;
      b.connected();
      old.connected(); // connect() sets _lastSequence = null
      const back = 30.5;
      for (var j = 0; j <= 312; j++) {
        c.now = back + j * p;
        b.packet(_pkt(j));
        old.packet(j);
        noReconnect.packet(j);
      }
      _report('restart', b, old, noReconnect);
      expect(b.newMeasurements, 1);
      expect(b.gaps, 1);
      expect(b.lostPackets, pyRound((back - lastT) / p) - 1);
      expect(b.lastGaps.first.cause, GapCause.bluetooth);
      // the rate starts again from the new measurement's first packet
      expect(b.deviceRate!.toStringAsFixed(3), '31.250');
      expect(b.deviceRateWall!.toStringAsFixed(3), '31.250');
      // the old counter: 0 with the reconnect a restart brings; without one,
      // the jump of the sequence
      expect(old.dropped, 0);
      expect(noReconnect.dropped, (0 - (100 + 312 + 1)) & 0xFFFF);
    },
  );

  test('reset: every count to zero, and a gap across it counted after it', () {
    final c = _FakeClocks();
    final b = c.bench();
    b.connected();
    for (var k = 0; k <= 100; k++) {
      c.now = k * p;
      if (k == 50) continue;
      b.packet(_pkt(100 + k));
    }
    expect(b.lostPackets, 1);
    c.now = 100 * p + 0.01;
    b.reset();
    expect(
      [b.packets, b.lostPackets, b.gaps, b.duplicates, b.newMeasurements],
      [0, 0, 0, 0, 0],
    );
    expect(b.lastGaps, isEmpty);
    expect(b.deviceRate, isNull);
    expect(b.sinceResetSeconds, 0);
    c.now = 103 * p;
    b.packet(_pkt(100 + 103)); // 101 and 102 lost across the reset
    expect([b.packets, b.lostPackets, b.gaps], [1, 2, 1]);
    expect(b.sinceResetSeconds, closeTo(3 * p - 0.01, 1e-12));
  });

  test('a notification that is not one packet: refused, nothing else', () {
    final c = _FakeClocks();
    final b = c.bench();
    b.connected();
    b.packet(_pkt(5));
    c.now = p;
    b.packet(Uint8List(20));
    expect(b.refused, 1);
    expect(b.packets, 1);
    c.now = 2 * p;
    b.packet(_pkt(6));
    expect([b.packets, b.lostPackets, b.refused], [2, 0, 1]);
  });
}

/// Seconds on a fake Stopwatch, and the phone's clock the same seconds after
/// a fixed time.
class _FakeClocks {
  double now = 0;
  final _base = DateTime(2026, 12, 17, 9);

  BleBench bench() => BleBench(
    monotonic: () => now,
    wall: () => _base.add(Duration(microseconds: (now * 1e6).round())),
  );
}

/// The app's old counter, as RealMunjiDeviceService._onEcgPacket counted
/// droppedPackets and connect() reset it until task 2w (the service needs
/// Bluetooth, so it cannot run here): a sequence that is not the last + 1
/// adds (sequence - (last + 1)) & 0xFFFF. RealMunjiDeviceService counts with
/// LinkCounter now (lib/services/link_counter.dart).
class _OldCounter {
  int? _last;
  int dropped = 0;

  void connected() => _last = null;

  void packet(int sequence) {
    final last = _last;
    if (last != null) {
      final expected = (last + 1) & 0xFFFF;
      if (sequence != expected) dropped += (sequence - expected) & 0xFFFF;
    }
    _last = sequence;
  }
}

void _report(String name, BleBench b, _OldCounter old, [_OldCounter? other]) {
  // ignore: avoid_print
  print(
    '$name: packets ${b.packets}, lost ${b.lostPackets}, gaps ${b.gaps}, '
    'duplicates ${b.duplicates}, new measurements ${b.newMeasurements}, '
    'rate ${b.deviceRate?.toStringAsFixed(3)} (Stopwatch) '
    '${b.deviceRateWall?.toStringAsFixed(3)} (phone clock); '
    'the old droppedPackets ${old.dropped}'
    '${other == null ? '' : ', without a reconnect ${other.dropped}'}',
  );
}

/// One packet of 8 zero samples numbered [seq], as the patch sends it.
Uint8List _pkt(int seq) {
  final b = ByteData(DeviceConfig.expectedPacketBytes);
  b.setUint16(0, seq & 0xFFFF, Endian.little);
  return b.buffer.asUint8List();
}
