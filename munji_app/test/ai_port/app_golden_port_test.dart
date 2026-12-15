import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/ai/ai_input.dart';
import 'package:munji_app/services/ecg_packet.dart';

/// The AI port against munji-ai's golden file: the patch's Bluetooth packets
/// of every case through the app's own parser, and the answers written to
/// port.json for munji-ai's checker.
///
///   flutter test test/ai_port/app_golden_port_test.dart
///
/// then, in munji-ai with its .venv active (-B: no .pyc written there):
///
///   python -B -m munji_ai.export.app_golden --check APP/build/ai_port/port.json --stages decoded
///
/// (APP: this app's folder, munji_app.)
///
/// MUNJI_GOLDEN    the golden file; read where it is, never copied here
///                 (default: munji-ai beside this repository's folder)
/// MUNJI_CASES     case names, comma-separated (default: every case)
/// MUNJI_PORT_OUT  where port.json goes (default: build/ai_port/port.json)
///
/// Stages so far: decoded.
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

  for (final c in cases) {
    final name = c['name'] as String;

    test(name, () {
      final bytes = base64.decode(c['packets_b64'] as String);
      final firstSequence = c['first_sequence'] as int;
      // not read by the AI path: time is the sample's number
      final receivedAt = DateTime.utc(2026, 12, 15);

      final decoded = <double>[];
      final ai = AiInput((first, mv) {
        for (var i = 0; i < mv.length; i++) {
          if ((first + i) % every == 0) decoded.add(mv[i]);
        }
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

      port[name] = {
        'decoded': {'samples': ai.count, 'mv': decoded},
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
    });
  }
}

/// JSON has no NaN or infinity: a number that is not finite is not known,
/// and is written as null.
Object? _jsonReady(Object? v) {
  if (v is double) return v.isFinite ? v : null;
  if (v is Map) return v.map((k, u) => MapEntry(k as String, _jsonReady(u)));
  if (v is List) return v.map(_jsonReady).toList();
  return v;
}
