import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/ai/packet_stream.dart';
import 'package:munji_app/services/device_config.dart';
import 'package:munji_app/services/link_counter.dart';

/// The app's packet-loss counter ([LinkCounter]), which
/// RealMunjiDeviceService's droppedPackets and packetsReceived read, on a fake
/// clock. The loss is counted by the team's rule (PacketStream,
/// munji_ai/inference/ble_packets.py): the packets the sequence proves were
/// sent and not received, within one connection. A duplicate is not a loss, a
/// new measurement is not a loss, and the gap before a connection's first
/// packet is not counted.
///
/// Each scenario runs on a new LinkCounter. connected() at 0.0 starts each.
/// Packets are 18 bytes: the sequence as uint16 little-endian, then 8 int16
/// zeros. sr(first, n, t0): n packets numbered from first (mod 65,536), at
/// t0 + i x 0.032 s. Lead byte 8 is a lead off (bit 3), 0 is on. Status byte
/// 0b00001 is charging with streaming off.
///
/// Expected (18 December 2026, written before the first run; the task file's,
/// from munji-ai's ble_packets.PacketStream on the same events with the rule,
/// munji_ai 068b3a6, Linux; the old counter's number where it differs):
///   A. Every number of the table, in each of the 10 scenarios:
///
///      scenario                              received  lost  old counter
///      S1 a duplicate                               4     0       65,535
///      S2 the turn                                  4     0
///      S3 three lost                                4     3
///      S4 link down 60 s, then 2 lost              15     2
///      S5 the patch restarted, link down           13     0
///      S6 a lead off of 35 s                       13     0
///      S7 on the charger 120 s                     13     0
///      S8 a reset                                   1     2
///      S9 a duplicate first after a reconnect       6     2           32
///      S10 not one packet                           0     0
///
///      duplicates: 1 in S1 and S9, 0 in the others. refused: 2 in S10, 0
///      in the others.
///   B. No regression. flutter test on main (d7e04d8) before this change:
///      198 passed, 1 skipped. After: the same, plus these tests;
///      test/ble_bench_test.dart passes as it is. flutter analyze: no new
///      issue (main has 1, valid_regexps in lib/services/input_rules.dart).
///   C. lib/ai and pubspec.yaml not changed: git diff --stat shows only the
///      service, the new counter and this test.
///
/// Result (18 December 2026, munji-app d7e04d8 plus this change):
///   A. 10 of 10 scenarios, every number of the table: received, lost,
///      duplicates and refused as expected; the old counter 65,535 in S1 and
///      32 in S9. As expected. After the first run one thing changed, in the
///      printed line only: reset() zeroes the old counter too, as the old
///      resetCounters() did (S8 printed 5, now 2); no check changed.
///   B. flutter test: 208 passed, 1 skipped (198 and 1 before, plus these
///      10); test/ble_bench_test.dart passes as it is; flutter analyze: the
///      same 1 issue as main. As expected.
///   C. git diff --stat: only lib/services/real_device_service.dart, with
///      lib/services/link_counter.dart and this test new; lib/ai and
///      pubspec.yaml not changed. As expected.
///   Planted changes, each undone after: the first packet after connected()
///   counted: S4 (1,877) and S9 (32) fail. A duplicate takes the first
///   packet: S9 (32) fails. A new measurement counted: S6 (1,093) and S7
///   (3,749) fail.
void main() {
  test('S1 a duplicate', () {
    final s = _Scenario();
    s.sr(100, 2, 0.0);
    s.packet(101, 0.064);
    s.sr(102, 2, 0.096);
    s.check(received: 4, lost: 0, duplicates: 1, old: 65535);
  });

  test('S2 the turn', () {
    final s = _Scenario();
    s.sr(65534, 4, 0.0);
    s.check(received: 4, lost: 0);
  });

  test('S3 three lost', () {
    final s = _Scenario();
    _s3(s);
    s.check(received: 4, lost: 3);
  });

  test('S4 link down 60 s, then 2 lost', () {
    final s = _Scenario();
    s.sr(200, 10, 0.0);
    s.disconnected(0.4);
    s.connected(60.2);
    s.sr(2085, 3, 60.288);
    s.sr(2090, 2, 60.416);
    s.check(received: 15, lost: 2);
  });

  test('S5 the patch restarted while the link was down', () {
    final s = _Scenario();
    s.sr(300, 10, 0.0);
    s.disconnected(0.4);
    s.connected(20.2);
    s.sr(0, 3, 20.288);
    s.check(received: 13, lost: 0);
  });

  test('S6 a lead off of 35 s', () {
    final s = _Scenario();
    s.lead(0, 0.0);
    s.sr(500, 10, 0.0);
    s.lead(8, 0.35);
    s.lead(0, 35.0);
    s.sr(510, 3, 35.288);
    s.check(received: 13, lost: 0);
  });

  test('S7 on the charger 120 s', () {
    final s = _Scenario();
    s.sr(700, 10, 0.0);
    s.status(0x01, 0.5);
    s.sr(710, 3, 120.288);
    s.check(received: 13, lost: 0);
  });

  test('S8 a reset', () {
    final s = _Scenario();
    _s3(s);
    s.reset();
    s.packet(19, 0.5);
    s.check(received: 1, lost: 2);
  });

  test('S9 a duplicate first after a reconnect', () {
    final s = _Scenario();
    s.sr(40, 3, 0.0);
    s.disconnected(0.08);
    s.connected(1.0);
    s.packet(42, 1.05);
    s.packet(73, 1.1);
    s.packet(74, 1.132);
    s.packet(77, 1.228);
    s.check(received: 6, lost: 2, duplicates: 1, old: 32);
  });

  test('S10 not one packet', () {
    final s = _Scenario();
    s.bytes(Uint8List(10), 0.0);
    s.bytes(Uint8List(19), 0.032);
    s.check(received: 0, lost: 0, refused: 2);
  });
}

/// S3's events: sr(10, 2, 0.0), sr(15, 2, 0.160).
void _s3(_Scenario s) {
  s.sr(10, 2, 0.0);
  s.sr(15, 2, 0.160);
}

/// A new LinkCounter on a fake clock, connected() at 0.0, with the app's old
/// counter beside it on the same packets (as RealMunjiDeviceService counted
/// droppedPackets before this change: a sequence that is not the last + 1
/// adds (sequence - (last + 1)) & 0xFFFF, and connect() forgot the last).
class _Scenario {
  _Scenario() {
    connected(0.0);
  }

  double _now = 0.0;
  late final LinkCounter counter = LinkCounter(monotonic: () => _now);
  int? _oldLast;
  int _oldDropped = 0;

  void connected(double t) {
    _now = t;
    counter.connected();
    _oldLast = null;
  }

  void disconnected(double t) {
    _now = t;
    counter.disconnected();
  }

  void lead(int byte, double t) {
    _now = t;
    counter.lead(byte);
  }

  void status(int byte, double t) {
    _now = t;
    counter.status(byte);
  }

  /// resetCounters(): the old counter was zeroed too, its last kept.
  void reset() {
    counter.reset();
    _oldDropped = 0;
  }

  /// A notification of these bytes at [t].
  void bytes(List<int> data, double t) {
    _now = t;
    counter.packet(data);
  }

  /// The packet numbered [seq] at [t].
  void packet(int seq, double t) {
    final b = ByteData(DeviceConfig.expectedPacketBytes);
    b.setUint16(0, seq & 0xFFFF, Endian.little);
    bytes(b.buffer.asUint8List(), t);
    final last = _oldLast;
    if (last != null) {
      final expected = (last + 1) & 0xFFFF;
      if (seq != expected) _oldDropped += (seq - expected) & 0xFFFF;
    }
    _oldLast = seq;
  }

  /// sr(first, n, t0): n packets numbered from first (mod 65,536), at
  /// t0 + i x 0.032 s.
  void sr(int first, int n, double t0) {
    for (var i = 0; i < n; i++) {
      packet((first + i) % PacketStream.sequenceMod, t0 + i * 0.032);
    }
  }

  /// The counter's numbers against the expected; the old counter's where
  /// [old] is given.
  void check({
    required int received,
    required int lost,
    int duplicates = 0,
    int refused = 0,
    int? old,
  }) {
    final c = counter;
    // ignore: avoid_print
    print(
      'received ${c.received}, lost ${c.lost}, duplicates ${c.duplicates}, '
      'refused ${c.refused}; the old counter $_oldDropped',
    );
    expect(
      [c.received, c.lost, c.duplicates, c.refused],
      [received, lost, duplicates, refused],
      reason: 'received, lost, duplicates, refused',
    );
    if (old != null) expect(_oldDropped, old, reason: 'the old counter');
  }
}
