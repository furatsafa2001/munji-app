import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/ai/ai_input.dart';
import 'package:munji_app/ai/ai_timeline.dart';
import 'package:munji_app/ai/packet_stream.dart';
import 'package:munji_app/services/device_config.dart';

/// The AI port against munji-ai's golden file version 2: the patch's
/// Bluetooth as the app receives it (packets, status, lead, the link and the
/// app's timer, on the phone's clock, gaps included) through the app's
/// PacketStream and AiTimeline, and the answers written to port_v2.json for
/// munji-ai's checker.
///
///   flutter test test/ai_port/app_golden_v2_port_test.dart
///
/// then, in munji-ai with its .venv active (-B: no .pyc written there):
///
///   python -B -m munji_ai.export.app_golden_v2 --check APP/build/ai_port/port_v2.json --stages decoded
///
/// (APP: this app's folder, munji_app.)
///
/// MUNJI_GOLDEN_V2  the golden file version 2; read where it is, never
///                  copied here (default: munji-ai beside this repository's
///                  folder)
/// MUNJI_CASES      case names, comma-separated (default: every case)
/// MUNJI_PORT_OUT   where port_v2.json goes (default:
///                  build/ai_port/port_v2.json)
/// MUNJI_EVENTS_OUT where to write each case's events in the order they were
///                  fed ([t, kind]), to check against munji-ai's event_list
///                  (not written without it)
///
/// Stages so far: decoded. Also here: munji-ai's tests/test_ble_stream.py,
/// check by check, on the app's PacketStream.
void main() {
  final env = Platform.environment;
  final goldenFile = File(
    env['MUNJI_GOLDEN_V2'] ??
        '../../../munji-ai/exports/app_reference_golden_v2.json',
  );
  final outFile = File(env['MUNJI_PORT_OUT'] ?? 'build/ai_port/port_v2.json');
  final eventsPath = env['MUNJI_EVENTS_OUT'];
  // A port_v2.json from an earlier run must never be checked as this run's:
  // removed first, so a run that skips or fails early leaves none.
  if (outFile.existsSync()) outFile.deleteSync();
  final only = (env['MUNJI_CASES'] ?? '')
      .split(',')
      .map((s) => s.trim())
      .where((s) => s.isNotEmpty)
      .toSet();

  _bleStreamChecks();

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
      final tl = AiTimeline();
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
      port[name] = {
        'decoded': {
          'samples': n,
          'mv': [for (var i = 0; i < n; i += every) raw[i]],
          'gaps': gaps,
          'measurements': tl.measurements,
          'stream': stream,
        },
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
    });
  }
}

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
