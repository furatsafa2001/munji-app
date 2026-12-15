import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/ai/ai_input.dart';
import 'package:munji_app/ai/stream_filter.dart';
import 'package:munji_app/services/ecg_packet.dart';

/// The AI port against munji-ai's golden file: the patch's Bluetooth packets
/// of every case through the app's own parser and the AI path's filter, and
/// the answers written to port.json for munji-ai's checker.
///
///   flutter test test/ai_port/app_golden_port_test.dart
///
/// then, in munji-ai with its .venv active (-B: no .pyc written there):
///
///   python -B -m munji_ai.export.app_golden --check APP/build/ai_port/port.json --stages decoded filter
///
/// (APP: this app's folder, munji_app.)
///
/// MUNJI_GOLDEN    the golden file; read where it is, never copied here
///                 (default: munji-ai beside this repository's folder)
/// MUNJI_CASES     case names, comma-separated (default: every case)
/// MUNJI_PORT_OUT  where port.json goes (default: build/ai_port/port.json)
///
/// Stages so far: decoded, filter.
void main() {
  final env = Platform.environment;
  final goldenFile = File(env['MUNJI_GOLDEN'] ??
      '../../../munji-ai/exports/app_reference_golden.json');
  final outFile = File(env['MUNJI_PORT_OUT'] ?? 'build/ai_port/port.json');
  // A port.json from an earlier run must never be checked as this run's:
  // removed first, so a run that skips or fails early leaves none.
  if (outFile.existsSync()) outFile.deleteSync();
  final only = (env['MUNJI_CASES'] ?? '')
      .split(',')
      .map((s) => s.trim())
      .where((s) => s.isNotEmpty)
      .toSet();

  if (!goldenFile.existsSync()) {
    test('app golden', () {},
        skip: 'no golden file at ${goldenFile.path} (set MUNJI_GOLDEN)');
    return;
  }

  final golden =
      jsonDecode(goldenFile.readAsStringSync()) as Map<String, dynamic>;
  final input = golden['input'] as Map<String, dynamic>;
  final packetBytes = input['packet_bytes'] as int;
  final every = golden['filter_every'] as int;
  final cases = (golden['cases'] as List)
      .cast<Map<String, dynamic>>()
      .where((c) => only.isEmpty || only.contains(c['name']))
      .toList();

  // case name -> {stage: answer}, written once every case has run
  final port = <String, Map<String, dynamic>>{};

  tearDownAll(() {
    outFile.parent.createSync(recursive: true);
    outFile.writeAsStringSync(jsonEncode(_jsonReady({'cases': port})));
    // ignore: avoid_print
    print('wrote ${outFile.path}: ${port.length} of '
        '${(golden['cases'] as List).length} cases');
  });

  test('every case asked for is in the golden file', () {
    final names = cases.map((c) => c['name']).toSet();
    expect(only.difference(names), isEmpty);
  });

  test("the filter's constants are the golden file's, bit for bit", () {
    final spec = golden['filter'] as Map<String, dynamic>;
    expect(StreamFilter.blockSamples, spec['block_samples'],
        reason: 'block_samples');
    expect(StreamFilter.lookaheadSamples, spec['lookahead_samples'],
        reason: 'lookahead_samples');
    for (final (key, ours) in [
      ('sos', StreamFilter.sos),
      ('zi', StreamFilter.zi),
    ]) {
      final theirs = (spec[key] as List).cast<List>();
      expect(ours.length, theirs.length, reason: '$key: rows');
      for (var r = 0; r < ours.length; r++) {
        expect(ours[r].length, theirs[r].length, reason: '$key[$r]: length');
        for (var k = 0; k < ours[r].length; k++) {
          final g = (theirs[r][k] as num).toDouble();
          expect(_bits(ours[r][k]), _bits(g),
              reason: '$key[$r][$k]: ${ours[r][k]}, the golden file $g');
        }
      }
    }
  });

  for (final c in cases) {
    final name = c['name'] as String;

    test(name, () {
      final bytes = base64.decode(c['packets_b64'] as String);
      final firstSequence = c['first_sequence'] as int;
      // not read by the AI path: time is the sample's number
      final receivedAt = DateTime.utc(2026, 12, 15);

      final decoded = <double>[];
      final everyMv = <double>[];
      final filter = StreamFilter();
      final filtered = <double>[];
      final ai = AiInput((first, mv) {
        for (var i = 0; i < mv.length; i++) {
          if ((first + i) % every == 0) decoded.add(mv[i]);
        }
        everyMv.addAll(mv);
        filtered.addAll(filter.push(mv));
      });

      var read = 0;
      var refused = 0;
      int? sequenceAtStart;
      final wraps = <int>[]; // packet numbers where the sequence went 65535 -> 0
      int? last;
      for (var at = 0; at < bytes.length; at += packetBytes) {
        // one Bluetooth notification
        final notification = Uint8List.sublistView(
            bytes, at, math.min(at + packetBytes, bytes.length));
        final unpacked = EcgPacket.unpack(notification);
        if (unpacked == null) {
          refused++;
          continue;
        }
        sequenceAtStart ??= unpacked.sequence;
        if (last == 0xFFFF && unpacked.sequence == 0) wraps.add(read);
        last = unpacked.sequence;
        read++;
        ai.add(EcgPacket(
          sequence: unpacked.sequence,
          samples: unpacked.samples,
          receivedAt: receivedAt,
        ));
      }
      filtered.addAll(filter.flush()); // the case's end

      port[name] = {
        'decoded': {'samples': ai.count, 'mv': decoded},
        'filter': [
          for (var i = 0; i < filtered.length; i += every) filtered[i],
        ],
      };

      // 1. the parser refused no notification
      expect(refused, 0, reason: 'notifications the parser refused');
      // 2. as many packets as the case has
      expect(read, c['packets'], reason: 'packets read');
      // 3. the sequence starts where the case says, wraps 65535 -> 0 once,
      //    after (65536 - first) packets (60 s), and the wrap is not a gap
      expect(sequenceAtStart, firstSequence, reason: 'first sequence');
      final wrapAt = 0x10000 - firstSequence;
      expect(wraps, read > wrapAt ? [wrapAt] : isEmpty,
          reason: 'where the sequence wraps');
      expect(ai.gaps, 0, reason: 'gaps counted');
      // 4. one filtered sample for every sample in, and as many filter
      //    values as the golden file has
      expect(filtered.length, ai.count, reason: 'filtered samples');
      expect((port[name]!['filter'] as List).length,
          ((c['expected'] as Map)['filter'] as List).length,
          reason: 'filter values');
      // 5. every filtered sample finite: port.json writes one that is not as
      //    null, and the checker's tolerance does not catch a null
      expect(filtered.indexWhere((v) => !v.isFinite), -1,
          reason: 'first filtered sample not finite');
      // 6. the same to the bit whatever the size of each push: 37 samples
      //    at a time, then the whole case at once on the same filter after
      //    reset(), against the packets' 8 at a time above
      final all = Float64List.fromList(everyMv);
      final perPacket = Float64List.fromList(filtered);
      final again = StreamFilter();
      expect(_firstDifference(_run(again, all, 37), perPacket), -1,
          reason: '37 at a time: first sample that differs');
      again.reset();
      expect(_firstDifference(_run(again, all, all.length), perPacket), -1,
          reason: 'the whole case after reset(): first sample that differs');
    });
  }
}

/// [mv] pushed [size] samples at a time, then flushed: every sample out.
Float64List _run(StreamFilter filter, Float64List mv, int size) {
  final out = <double>[];
  for (var at = 0; at < mv.length; at += size) {
    out.addAll(filter
        .push(Float64List.sublistView(mv, at, math.min(at + size, mv.length))));
  }
  out.addAll(filter.flush());
  return Float64List.fromList(out);
}

/// A double's 64 bits: -0.0 and 0.0 differ, a NaN is equal to itself.
int _bits(double v) => (ByteData(8)..setFloat64(0, v)).getInt64(0);

/// The first sample where [a] and [b] differ in any bit, or the shorter's
/// length when one is longer; -1 when they are the same.
int _firstDifference(Float64List a, Float64List b) {
  final x = Int64List.sublistView(a);
  final y = Int64List.sublistView(b);
  final n = math.min(x.length, y.length);
  for (var i = 0; i < n; i++) {
    if (x[i] != y[i]) return i;
  }
  return x.length == y.length ? -1 : n;
}

/// JSON has no NaN or infinity: a number that is not finite is not known,
/// and is written as null.
Object? _jsonReady(Object? v) {
  if (v is double) return v.isFinite ? v : null;
  if (v is Map) return v.map((k, u) => MapEntry(k as String, _jsonReady(u)));
  if (v is List) return v.map(_jsonReady).toList();
  return v;
}
