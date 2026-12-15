import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_litert/native.dart' show Interpreter;
import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/ai/ai_input.dart';
import 'package:munji_app/ai/gate_frames.dart';
import 'package:munji_app/ai/quality_gate.dart';
import 'package:munji_app/ai/stream_filter.dart';
import 'package:munji_app/services/ecg_packet.dart';

/// The AI port against munji-ai's golden file: the patch's Bluetooth packets
/// of every case through the app's own parser, the AI path's filter and the
/// quality gate, and the answers written to port.json for munji-ai's checker.
///
///   flutter test test/ai_port/app_golden_port_test.dart
///
/// then, in munji-ai with its .venv active (-B: no .pyc written there):
///
///   python -B -m munji_ai.export.app_golden --check APP/build/ai_port/port.json --stages decoded filter gate
///
/// (APP: this app's folder, munji_app.)
///
/// MUNJI_GOLDEN       the golden file; read where it is, never copied here
///                    (default: munji-ai beside this repository's folder)
/// MUNJI_GATE_GOLDEN  the gate model's own golden file, beside the model
///                    (default: quality_gate_golden.json beside MUNJI_GOLDEN)
/// MUNJI_NUMPY_BLOCKS a folder with numpy's gate inputs (manifest.json,
///                    blocks_in.f64, blocks_out.f32) to check normalize
///                    against bit for bit; that test is skipped without it
/// MUNJI_CASES        case names, comma-separated (default: every case)
/// MUNJI_PORT_OUT     where port.json goes (default: build/ai_port/port.json)
///
/// Stages so far: decoded, filter, gate.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized(); // rootBundle, for the model
  final env = Platform.environment;
  final goldenFile = File(env['MUNJI_GOLDEN'] ??
      '../../../munji-ai/exports/app_reference_golden.json');
  final gateGoldenFile = File(env['MUNJI_GATE_GOLDEN'] ??
      '${goldenFile.parent.path}/quality_gate_golden.json');
  final numpyBlocks = env['MUNJI_NUMPY_BLOCKS'];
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
  // case name -> the filtered samples and the gate's frames, for the numpy
  // check after the cases
  final filteredOf = <String, Float64List>{};
  final framesOf = <String, List<GateFrame>>{};

  late QualityGate gate;
  setUpAll(() async {
    gate = await QualityGate.fromAsset();
    // the runtime that loaded, as its library reports itself
    // ignore: avoid_print
    print('the gate runs on LiteRT ${Interpreter.version} '
        '(Interpreter.version)');
  });

  tearDownAll(() {
    gate.close();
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

  test("the gate asset is munji-ai's exports/quality_gate.tflite, byte for byte",
      () async {
    final data = await rootBundle.load(QualityGate.asset);
    final ours =
        data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    final theirs =
        File('${gateGoldenFile.parent.path}/quality_gate.tflite')
            .readAsBytesSync();
    expect(ours.length, theirs.length, reason: 'bytes');
    var first = -1;
    for (var i = 0; i < ours.length && first < 0; i++) {
      if (ours[i] != theirs[i]) first = i;
    }
    expect(first, -1, reason: 'first byte that differs');
  });

  test('the gate model on its own: quality_gate_golden.json', () {
    final g =
        jsonDecode(gateGoldenFile.readAsStringSync()) as Map<String, dynamic>;
    final tolerance = ((golden['tolerances'] as Map)['p'] as num).toDouble();
    expect(g['output_order'], ['p_usable'], reason: 'output_order');
    final gc = (g['cases'] as List).cast<Map<String, dynamic>>();
    expect(gc, isNotEmpty, reason: 'cases');
    var worst = 0.0;
    var at = '';
    for (var i = 0; i < gc.length; i++) {
      final input = Float32List.fromList([
        for (final v in gc[i]['input'] as List) (v as num).toDouble(),
      ]);
      final expected = ((gc[i]['expected'] as List).single as num).toDouble();
      final p = gate.run(input);
      expect(p.isFinite, isTrue, reason: 'case $i (${gc[i]['label']}): p $p');
      final d = (p - expected).abs();
      if (d > worst) {
        worst = d;
        at = 'case $i (${gc[i]['label']}): $p, expected $expected';
      }
      expect(d, lessThanOrEqualTo(tolerance),
          reason: 'case $i (${gc[i]['label']}): $p, expected $expected');
    }
    // ignore: avoid_print
    print('the gate model on its own: ${gc.length} cases, largest |p - '
        'expected| ${worst.toStringAsExponential(2)}${at.isEmpty ? '' : ' at $at'}'
        ' (tolerance $tolerance)');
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
      final framer = GateFramer();
      final frames = <GateFrame>[];
      void take(Float64List y) {
        filtered.addAll(y);
        frames.addAll(framer.push(y));
      }

      final ai = AiInput((first, mv) {
        for (var i = 0; i < mv.length; i++) {
          if ((first + i) % every == 0) decoded.add(mv[i]);
        }
        everyMv.addAll(mv);
        take(filter.push(mv));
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
      take(filter.flush()); // the case's end
      final gateRows = [
        for (final f in frames) [f.start, gate.run(f.input)],
      ];

      port[name] = {
        'decoded': {'samples': ai.count, 'mv': decoded},
        'filter': [
          for (var i = 0; i < filtered.length; i += every) filtered[i],
        ],
        'gate': gateRows,
      };
      filteredOf[name] = Float64List.fromList(filtered);
      framesOf[name] = frames;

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
      // 7. one gate row for every whole 5 s block, on the grid from sample
      //    0, as many as the golden file has, at the same samples
      const q = GateFramer.blockSamples;
      final expectedGate = (c['expected'] as Map)['gate'] as List;
      expect(gateRows.length, ai.count ~/ q, reason: 'gate rows');
      expect(gateRows.length, expectedGate.length,
          reason: "gate rows, the golden file's");
      for (var b = 0; b < gateRows.length; b++) {
        expect(gateRows[b][0], b * q, reason: 'gate row $b: start');
        expect(gateRows[b][0], (expectedGate[b] as List)[0],
            reason: "gate row $b: start, the golden file's");
      }
      // 8. every p finite, for the same reason as 5
      expect(gateRows.indexWhere((r) => !(r[1] as double).isFinite), -1,
          reason: 'first gate row whose p is not finite');
      // 9. the gate's frames the same to the bit whatever the size of each
      //    push: the filtered samples 37 at a time, then the whole case on
      //    the same GateFramer after reset()
      for (final size in [37, perPacket.length]) {
        framer.reset();
        final refed = <GateFrame>[];
        for (var at = 0; at < perPacket.length; at += size) {
          refed.addAll(framer.push(Float64List.sublistView(
              perPacket, at, math.min(at + size, perPacket.length))));
        }
        expect(refed.length, frames.length, reason: '$size at a time: frames');
        for (var b = 0; b < frames.length; b++) {
          expect(refed[b].start, frames[b].start,
              reason: '$size at a time: frame $b start');
          expect(_firstDifference32(refed[b].input, frames[b].input), -1,
              reason: '$size at a time: frame $b, first value that differs');
        }
      }
    });
  }

  test("the gate's inputs are numpy's, bit for bit (MUNJI_NUMPY_BLOCKS)", () {
    final dir = numpyBlocks!;
    final manifest = jsonDecode(File('$dir/manifest.json').readAsStringSync())
        as Map<String, dynamic>;
    const q = GateFramer.blockSamples;
    expect(manifest['block_samples'], q, reason: 'block_samples');
    final blocks = manifest['blocks'] as int;
    final inAll =
        Float64List.sublistView(File('$dir/blocks_in.f64').readAsBytesSync());
    final outAll =
        Float32List.sublistView(File('$dir/blocks_out.f32').readAsBytesSync());
    expect(inAll.length, blocks * q, reason: 'blocks_in.f64 values');
    expect(outAll.length, blocks * q, reason: 'blocks_out.f32 values');
    final byName = {
      for (final m in (manifest['cases'] as List).cast<Map<String, dynamic>>())
        m['name'] as String: m,
    };
    expect(byName.keys.toSet(), containsAll(framesOf.keys),
        reason: 'cases numpy has');
    final blocksTally = _Tally(), framesTally = _Tally(), aloneTally = _Tally();
    for (final name in framesOf.keys) {
      final m = byName[name]!;
      final first = m['first_block'] as int;
      final starts = (m['starts'] as List).cast<int>();
      final frames = framesOf[name]!;
      final x = filteredOf[name]!;
      expect(frames.map((f) => f.start).toList(), starts,
          reason: '$name: starts');
      for (var b = 0; b < frames.length; b++) {
        final from = (first + b) * q;
        final npIn = Float64List.sublistView(inAll, from, from + q);
        final npOut = Float32List.sublistView(outAll, from, from + q);
        // the filtered block, the frame from it, and normalize alone on
        // numpy's own block
        blocksTally.f64(
            Float64List.sublistView(x, starts[b], starts[b] + q), npIn);
        framesTally.f32(frames[b].input, npOut);
        aloneTally.f32(
            GateFramer.normalize(Float64List.fromList(npIn)), npOut);
      }
    }
    // ignore: avoid_print
    print('numpy check: blocks f64 $blocksTally; frames f32 $framesTally; '
        'normalize alone f32 $aloneTally');
    for (final (what, t) in [
      ('filtered blocks', blocksTally),
      ('frames', framesTally),
      ('normalize alone', aloneTally),
    ]) {
      expect(t.same, t.count, reason: '$what: $t');
    }
  },
      skip: numpyBlocks == null
          ? 'MUNJI_NUMPY_BLOCKS not set (numpy_gate_blocks.py makes the folder)'
          : false);
}

/// Values compared to the bit: how many, how many the same, and the largest
/// |difference| and float32 ULPs among the others.
class _Tally {
  int count = 0, same = 0, maxUlp = 0;
  double maxDiff = 0;

  void f64(Float64List a, Float64List b) {
    final x = Int64List.sublistView(a), y = Int64List.sublistView(b);
    for (var i = 0; i < x.length; i++) {
      count++;
      if (x[i] == y[i]) {
        same++;
      } else {
        maxDiff = math.max(maxDiff, (a[i] - b[i]).abs());
      }
    }
  }

  void f32(Float32List a, Float32List b) {
    final x = Int32List.sublistView(a), y = Int32List.sublistView(b);
    for (var i = 0; i < x.length; i++) {
      count++;
      if (x[i] == y[i]) {
        same++;
      } else {
        maxDiff = math.max(maxDiff, (a[i] - b[i]).abs());
        maxUlp = math.max(maxUlp, (_ordered(x[i]) - _ordered(y[i])).abs());
      }
    }
  }

  // float32 bits in an order where neighbours differ by 1
  static int _ordered(int bits) => bits < 0 ? -0x80000000 - bits : bits;

  @override
  String toString() => '$same of $count the same'
      '${same == count ? '' : ', largest |difference| '
          '${maxDiff.toStringAsExponential(2)}, $maxUlp ULP (float32)'}';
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

/// [_firstDifference] for float32 values.
int _firstDifference32(Float32List a, Float32List b) {
  final x = Int32List.sublistView(a);
  final y = Int32List.sublistView(b);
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
