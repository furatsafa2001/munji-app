import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter_litert/native.dart' show Interpreter;
import 'package:flutter_test/flutter_test.dart' hide test;
import 'package:munji_app/ai/ai_calls.dart';
import 'package:munji_app/ai/ai_input.dart';
import 'package:munji_app/ai/ai_signal.dart';
import 'package:munji_app/ai/beat_segmenter.dart';
import 'package:munji_app/ai/beat_windows.dart';
import 'package:munji_app/ai/decision_layer.dart';
import 'package:munji_app/ai/gate_frames.dart';
import 'package:munji_app/ai/quality_gate.dart';
import 'package:munji_app/ai/rhythm_net.dart';
import 'package:munji_app/ai/shockable_net.dart';
import 'package:munji_app/ai/stream_filter.dart';
import 'package:munji_app/ai/template_comparator.dart';
import 'package:munji_app/ai/vfvt_namer.dart';
import 'package:munji_app/ai/wide_baseline.dart';
import 'package:munji_app/services/device_config.dart';
import 'package:munji_app/services/ecg_packet.dart';

import 'calls_check.dart';
import 'comparator_check.dart';
import 'golden_test_timeout.dart';
import 'patch_on_check.dart';

// The tests against munji-ai's golden file version 1, moved here from
// app_golden_port_test.dart (what it runs is described there) so the
// computer's test and the phone's (integration_test/device_golden_test.dart)
// run the same code. Only where the files are differs: GoldenV1Files.

/// The files the version 1 suite reads and the one it writes.
class GoldenV1Files {
  GoldenV1Files({
    required this.golden,
    required this.gateGolden,
    required this.beatGolden,
    required this.shockGolden,
    required this.rhythmGolden,
    required this.vfvtGolden,
    required this.wideGolden,
    required this.comparatorGolden,
    required this.numpyBlocks,
    required this.out,
    required this.only,
  });

  /// On the computer: the environment variables app_golden_port_test.dart
  /// lists, with the same defaults (munji-ai beside this repository's
  /// folder; port.json in build/ai_port).
  factory GoldenV1Files.fromEnvironment(Map<String, String> env) {
    final goldenFile = File(env['MUNJI_GOLDEN'] ??
        '../../../munji-ai/exports/app_reference_golden.json');
    return GoldenV1Files(
      golden: goldenFile,
      gateGolden: File(env['MUNJI_GATE_GOLDEN'] ??
          '${goldenFile.parent.path}/quality_gate_golden.json'),
      beatGolden: File(env['MUNJI_BEAT_GOLDEN'] ??
          '${goldenFile.parent.path}/beat_segmenter_golden.json'),
      shockGolden: File(env['MUNJI_SHOCK_GOLDEN'] ??
          '${goldenFile.parent.path}/shockable_net_golden.json'),
      rhythmGolden: File(env['MUNJI_RHYTHM_GOLDEN'] ??
          '${goldenFile.parent.path}/rhythm_net_golden.json'),
      vfvtGolden: File(env['MUNJI_VFVT_GOLDEN'] ??
          '${goldenFile.parent.path}/vfvt_namer_golden.json'),
      wideGolden: File(env['MUNJI_WIDE_GOLDEN'] ??
          '${goldenFile.parent.path}/wide_baseline_golden.json'),
      comparatorGolden: File(env['MUNJI_COMPARATOR_GOLDEN'] ??
          '${goldenFile.parent.path}/template_comparator_golden.json'),
      numpyBlocks: env['MUNJI_NUMPY_BLOCKS'],
      out: File(env['MUNJI_PORT_OUT'] ?? 'build/ai_port/port.json'),
      only: (env['MUNJI_CASES'] ?? '')
          .split(',')
          .map((s) => s.trim())
          .where((s) => s.isNotEmpty)
          .toSet(),
    );
  }

  /// On the phone: every file in [dir] under munji-ai's exports/ names,
  /// port.json written there too; every case, no numpy blocks.
  factory GoldenV1Files.inDirectory(String dir) => GoldenV1Files(
        golden: File('$dir/app_reference_golden.json'),
        gateGolden: File('$dir/quality_gate_golden.json'),
        beatGolden: File('$dir/beat_segmenter_golden.json'),
        shockGolden: File('$dir/shockable_net_golden.json'),
        rhythmGolden: File('$dir/rhythm_net_golden.json'),
        vfvtGolden: File('$dir/vfvt_namer_golden.json'),
        wideGolden: File('$dir/wide_baseline_golden.json'),
        comparatorGolden: File('$dir/template_comparator_golden.json'),
        numpyBlocks: null,
        out: File('$dir/port.json'),
        only: const {},
      );

  final File golden;
  final File gateGolden;
  final File beatGolden;
  final File shockGolden;
  final File rhythmGolden;
  final File vfvtGolden;
  final File wideGolden;
  final File comparatorGolden;

  /// numpy's gate inputs (MUNJI_NUMPY_BLOCKS); that test is skipped without.
  final String? numpyBlocks;

  /// Where port.json goes.
  final File out;

  /// Case names to run; every case when empty.
  final Set<String> only;
}

/// Every test of app_golden_port_test.dart, on [files]. Returns each case's
/// filtered samples (filled as the case tests run), for the phone's timing.
Map<String, Float64List> goldenV1Tests(GoldenV1Files files) {
  final goldenFile = files.golden;
  final gateGoldenFile = files.gateGolden;
  final beatGoldenFile = files.beatGolden;
  final shockGoldenFile = files.shockGolden;
  final rhythmGoldenFile = files.rhythmGolden;
  final vfvtGoldenFile = files.vfvtGolden;
  final wideGoldenFile = files.wideGolden;
  final comparatorGoldenFile = files.comparatorGolden;
  final numpyBlocks = files.numpyBlocks;
  final outFile = files.out;
  // A port.json from an earlier run must never be checked as this run's:
  // removed first, so a run that skips or fails early leaves none.
  if (outFile.existsSync()) outFile.deleteSync();
  final only = files.only;

  if (!goldenFile.existsSync()) {
    test('app golden', () {},
        skip: 'no golden file at ${goldenFile.path} (set MUNJI_GOLDEN)');
    return {};
  }

  final golden =
      jsonDecode(goldenFile.readAsStringSync()) as Map<String, dynamic>;
  final input = golden['input'] as Map<String, dynamic>;
  final packetBytes = input['packet_bytes'] as int;
  final every = golden['filter_every'] as int;
  final fs = golden['fs'] as int;
  // the margin under which two classes nearly tie at a sample
  final tie = ((golden['tolerances'] as Map)['margin'] as num).toDouble();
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
  late BeatSegmenter beat;
  late ShockableNet shockable;
  late RhythmNet rhythm;
  late VfvtNamer namer;
  late WideBaseline wideBaseline;
  late TemplateComparator comparator;
  setUpAll(() async {
    gate = await QualityGate.fromAsset();
    beat = await BeatSegmenter.fromAsset();
    shockable = await ShockableNet.fromAsset();
    rhythm = await RhythmNet.fromAsset();
    namer = await VfvtNamer.fromAsset();
    wideBaseline = await WideBaseline.fromAsset();
    comparator = await TemplateComparator.fromAsset();
    // the runtime that loaded, as its library reports itself
    // ignore: avoid_print
    print('the gate runs on LiteRT ${Interpreter.version} '
        '(Interpreter.version)');
  });

  tearDownAll(() {
    gate.close();
    beat.close();
    shockable.close();
    rhythm.close();
    wideBaseline.close();
    comparator.close();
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

  test("the beat asset is munji-ai's exports/beat_segmenter.tflite, byte for byte",
      () async {
    final data = await rootBundle.load(BeatSegmenter.asset);
    final ours =
        data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    final theirs =
        File('${beatGoldenFile.parent.path}/beat_segmenter.tflite')
            .readAsBytesSync();
    expect(ours.length, theirs.length, reason: 'bytes');
    var first = -1;
    for (var i = 0; i < ours.length && first < 0; i++) {
      if (ours[i] != theirs[i]) first = i;
    }
    expect(first, -1, reason: 'first byte that differs');
  });

  test('the beat post-processing on its own: postprocess_cases', () {
    final g =
        jsonDecode(beatGoldenFile.readAsStringSync()) as Map<String, dynamic>;
    expect(g['output_order'], BeatPost.classes, reason: 'output_order');
    expect(g['min_region_samples'], BeatPost.minRegionSamples,
        reason: 'min_region_samples');
    final pc = (g['postprocess_cases'] as List).cast<Map<String, dynamic>>();
    expect(pc, isNotEmpty, reason: 'postprocess_cases');
    for (final p in pc) {
      final mask = Uint8List.fromList([
        for (final r in (p['runs'] as List).cast<List>())
          for (var k = 0; k < (r[1] as int); k++) r[0] as int,
      ]);
      expect(mask.length, p['length'], reason: '${p['why']}: length');
      expect(_beatList(BeatPost.events(BeatPost.cleanMask(mask))),
          p['expected_beats'],
          reason: p['why'] as String);
    }
    // ignore: avoid_print
    print('the beat post-processing on its own: ${pc.length} of ${pc.length} '
        'cases the same');
  });

  test('the beat model on its own: beat_segmenter_golden.json', () {
    final g =
        jsonDecode(beatGoldenFile.readAsStringSync()) as Map<String, dynamic>;
    final bc = (g['cases'] as List).cast<Map<String, dynamic>>();
    expect(bc, isNotEmpty, reason: 'cases');
    var samples = 0, nearTie = 0, nearTieDiffer = 0, beatsDiffer = 0;
    final tiedWindows = <int>[];
    var least = double.infinity;
    for (final c in bc) {
      final window = c['window'] as int;
      final input = Float32List.fromList([
        for (final v in c['input'] as List) (v as num).toDouble(),
      ]);
      final probs = beat.run(input);
      final mask = BeatPost.argmax(probs);
      final gaps = BeatPost.gaps(probs);
      final expectedMask = (c['expected_mask'] as List).cast<int>();
      expect(mask.length, expectedMask.length, reason: 'window $window: mask');
      var tied = false;
      for (var i = 0; i < mask.length; i++) {
        samples++;
        if (gaps[i] < least) least = gaps[i];
        final near = gaps[i] < tie;
        if (near) {
          nearTie++;
          tied = true;
        }
        if (mask[i] != expectedMask[i]) {
          // a class may change only where two classes nearly tie
          expect(near, isTrue,
              reason: 'window $window, sample $i: class ${mask[i]}, expected '
                  '${expectedMask[i]}, gap ${gaps[i]} (not under $tie)');
          nearTieDiffer++;
        }
      }
      if (tied) tiedWindows.add(window);
      final beats = _beatList(BeatPost.events(BeatPost.cleanMask(mask)));
      if (!_sameJson(beats, c['expected_beats'])) {
        expect(tied, isTrue,
            reason: 'window $window: the beats differ with no near tie');
        beatsDiffer++;
      }
    }
    // ignore: avoid_print
    print('the beat model on its own: ${bc.length} windows, $samples samples; '
        '$nearTie samples where the two largest are under $tie apart, '
        '$nearTieDiffer of them of another class, in windows $tiedWindows; '
        '$beatsDiffer windows whose beats differ; smallest gap '
        '${least.toStringAsExponential(2)}');
  });

  test("the ShockableNet asset is munji-ai's exports/shockable_net.tflite, "
      'byte for byte', () async {
    final data = await rootBundle.load(ShockableNet.asset);
    final ours =
        data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    final theirs = File('${shockGoldenFile.parent.path}/shockable_net.tflite')
        .readAsBytesSync();
    expect(ours.length, theirs.length, reason: 'bytes');
    var first = -1;
    for (var i = 0; i < ours.length && first < 0; i++) {
      if (ours[i] != theirs[i]) first = i;
    }
    expect(first, -1, reason: 'first byte that differs');
  });

  test('ShockableNet on its own: shockable_net_golden.json', () {
    final g =
        jsonDecode(shockGoldenFile.readAsStringSync()) as Map<String, dynamic>;
    final tolerance = ((golden['tolerances'] as Map)['p'] as num).toDouble();
    expect(g['output_order'], ['p_shockable'], reason: 'output_order');
    final sc = (g['cases'] as List).cast<Map<String, dynamic>>();
    expect(sc.length, 20, reason: 'cases');
    var worst = 0.0;
    var at = '';
    for (var i = 0; i < sc.length; i++) {
      final input = Float32List.fromList([
        for (final v in sc[i]['input'] as List) (v as num).toDouble(),
      ]);
      final expected = ((sc[i]['expected'] as List).single as num).toDouble();
      final p = shockable.run(input);
      expect(p.isFinite, isTrue, reason: 'case $i (${sc[i]['label']}): p $p');
      final d = (p - expected).abs();
      if (d > worst) {
        worst = d;
        at = 'case $i (${sc[i]['label']}): $p, expected $expected';
      }
      expect(d, lessThanOrEqualTo(tolerance),
          reason: 'case $i (${sc[i]['label']}): $p, expected $expected');
    }
    // ignore: avoid_print
    print('ShockableNet on its own: ${sc.length} cases, largest |p - '
        'expected| ${worst.toStringAsExponential(2)}${at.isEmpty ? '' : ' at $at'}'
        ' (tolerance $tolerance)');
  });

  test("the RhythmNet asset is munji-ai's exports/rhythm_net.tflite, "
      'byte for byte', () async {
    final data = await rootBundle.load(RhythmNet.asset);
    final ours =
        data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    final theirs = File('${rhythmGoldenFile.parent.path}/rhythm_net.tflite')
        .readAsBytesSync();
    expect(ours.length, theirs.length, reason: 'bytes');
    var first = -1;
    for (var i = 0; i < ours.length && first < 0; i++) {
      if (ours[i] != theirs[i]) first = i;
    }
    expect(first, -1, reason: 'first byte that differs');
  });

  test('RhythmNet on its own: rhythm_net_golden.json', () {
    final g =
        jsonDecode(rhythmGoldenFile.readAsStringSync()) as Map<String, dynamic>;
    final tolerance = ((golden['tolerances'] as Map)['p'] as num).toDouble();
    const order = ['NSR', 'AF', 'OTHER'];
    expect(g['output_order'], order, reason: 'output_order');
    final rc = (g['cases'] as List).cast<Map<String, dynamic>>();
    expect(rc.length, 20, reason: 'cases');
    var worst = 0.0;
    var at = '';
    for (var i = 0; i < rc.length; i++) {
      final input = Float32List.fromList([
        for (final v in rc[i]['input'] as List) (v as num).toDouble(),
      ]);
      final expected = [
        for (final v in rc[i]['expected'] as List) (v as num).toDouble(),
      ];
      expect(expected.length, 3, reason: 'case $i: expected');
      final p = rhythm.run(input);
      for (var j = 0; j < 3; j++) {
        final what = 'case $i (${rc[i]['label']}): P(${order[j]}) ${p[j]}, '
            'expected ${expected[j]}';
        expect(p[j].isFinite, isTrue, reason: what);
        final d = (p[j] - expected[j]).abs();
        if (d > worst) {
          worst = d;
          at = what;
        }
        expect(d, lessThanOrEqualTo(tolerance), reason: what);
      }
    }
    // ignore: avoid_print
    print('RhythmNet on its own: ${rc.length} cases, largest |p - '
        'expected| ${worst.toStringAsExponential(2)}${at.isEmpty ? '' : ' at $at'}'
        ' (tolerance $tolerance)');
  });

  test("the namer asset's pipeline is munji-ai's exports/vfvt_namer.json's",
      () async {
    final ours = (jsonDecode(await rootBundle.loadString(VfvtNamer.asset))
        as Map<String, dynamic>)['pipeline'] as Map<String, dynamic>;
    final theirs = (jsonDecode(
            File('${vfvtGoldenFile.parent.path}/vfvt_namer.json')
                .readAsStringSync()) as Map<String, dynamic>)['pipeline']
        as Map<String, dynamic>;
    expect(ours['features'], VfvtNamer.featureNames, reason: 'features');
    for (final k in ['features', 'fill', 'mean', 'scale', 'coef', 'intercept']) {
      expect(ours[k], theirs[k], reason: k);
    }
    for (final k in ['fill', 'mean', 'scale', 'coef']) {
      final v = {'fill': namer.fill, 'mean': namer.mean,
          'scale': namer.scale, 'coef': namer.coef}[k]!;
      expect(v, [for (final x in theirs[k] as List) (x as num).toDouble()],
          reason: 'the namer read $k');
    }
    expect(namer.intercept, (theirs['intercept'] as num).toDouble(),
        reason: 'the namer read intercept');
  });

  test('the VF/VT namer on its own: vfvt_namer_golden.json', () {
    final g =
        jsonDecode(vfvtGoldenFile.readAsStringSync()) as Map<String, dynamic>;
    expect(g['features'], VfvtNamer.featureNames, reason: 'features');
    final vc = (g['cases'] as List).cast<Map<String, dynamic>>();
    expect(vc.length, 31, reason: 'cases');
    // tests/test_vfvt_namer.py golden_matches: np.allclose(atol=1e-9)
    // on the measures (rtol 1e-5, its default), 1e-9 on p_vt
    const atol = 1e-9, rtol = 1e-5;
    var nulls = 0;
    var worstF = 0.0; // |diff| / (atol + rtol |expected|)
    var worstP = 0.0;
    var atF = '';
    for (var i = 0; i < vc.length; i++) {
      final input = Float64List.fromList([
        for (final v in vc[i]['input'] as List) (v as num).toDouble(),
      ]);
      final f = VfvtNamer.features(input);
      final want = vc[i]['features'] as List;
      for (var j = 0; j < want.length; j++) {
        final what = 'case $i (${vc[i]['label']}): '
            '${VfvtNamer.featureNames[j]} ${f[j]}, expected ${want[j]}';
        if (want[j] == null) {
          nulls++;
          expect(f[j].isNaN, isTrue, reason: what);
          continue;
        }
        final e = (want[j] as num).toDouble();
        final d = (f[j] - e).abs();
        expect(d <= atol + rtol * e.abs(), isTrue, reason: what);
        final r = d / (atol + rtol * e.abs());
        if (r > worstF) {
          worstF = r;
          atF = what;
        }
      }
      final p = namer.pVtFromFeatures(f);
      final dp = (p - (vc[i]['p_vt'] as num).toDouble()).abs();
      if (dp > worstP) worstP = dp;
      expect(dp, lessThanOrEqualTo(atol),
          reason: 'case $i (${vc[i]['label']}): p_vt $p, expected '
              '${vc[i]['p_vt']}');
    }
    expect(nulls, 20, reason: 'null measures (bpm_signal)');
    // ignore: avoid_print
    print('the VF/VT namer on its own: ${vc.length} cases, $nulls null '
        'measures; largest measure difference '
        '${worstF.toStringAsExponential(2)} of its limit${atF.isEmpty ? '' : ' at $atF'}; '
        'largest |p_vt - expected| ${worstP.toStringAsExponential(2)} (limit $atol)');
  });

  // ---------------------------------------------- the two small models
  // WideBaseline and TemplateComparator on their own golden files: their
  // preparation in Dart (prep, align, pair_inputs, size_ratio) and the
  // models. Not tied to patch_on or the comparator stage yet.
  Map<String, dynamic> readJson(File f) =>
      jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
  List<double> doubles(Object? v) => [
        for (final x in v as List) (x as num).toDouble(),
      ];
  // the first index where two float32 lists differ, -1 if none
  int firstOff(Float32List a, List<double> b) {
    if (a.length != b.length) return 0;
    final want = Float32List.fromList(b);
    for (var i = 0; i < a.length; i++) {
      if (a[i] != want[i] && !(a[i].isNaN && want[i].isNaN)) return i;
    }
    return -1;
  }

  Future<void> sameAsset(String asset, File theirs) async {
    final data = await rootBundle.load(asset);
    final ours =
        data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    final t = theirs.readAsBytesSync();
    expect(ours.length, t.length, reason: '$asset: bytes');
    var first = -1;
    for (var i = 0; i < ours.length && first < 0; i++) {
      if (ours[i] != t[i]) first = i;
    }
    expect(first, -1, reason: '$asset: first byte that differs');
  }

  test("the WideBaseline asset is munji-ai's exports/wide_baseline.tflite, "
      'byte for byte', () async {
    await sameAsset(WideBaseline.asset,
        File('${wideGoldenFile.parent.path}/wide_baseline.tflite'));
  });

  test("the TemplateComparator asset is munji-ai's "
      'exports/template_comparator.tflite, byte for byte', () async {
    await sameAsset(TemplateComparator.asset,
        File('${comparatorGoldenFile.parent.path}/template_comparator.tflite'));
  });

  test("the two models' numbers are their JSON's, exactly", () {
    final w = readJson(File('${wideGoldenFile.parent.path}/wide_baseline.json'));
    final c = readJson(
        File('${comparatorGoldenFile.parent.path}/template_comparator.json'));
    final wg = readJson(wideGoldenFile);
    final cg = readJson(comparatorGoldenFile);
    final limits = doubles((c['size_check'] as Map)['limits']);
    expect(WideBaseline.threshold,
        ((w['decision'] as Map)['threshold'] as num).toDouble(),
        reason: 'wide_baseline.json decision.threshold');
    expect((w['decision'] as Map)['comparison'], '>', reason: 'wide: >');
    expect(TemplateComparator.threshold,
        ((c['decision'] as Map)['threshold'] as num).toDouble(),
        reason: 'template_comparator.json decision.threshold');
    expect((c['decision'] as Map)['comparison'], '>', reason: 'unlike: >');
    expect([TemplateComparator.sizeLow, TemplateComparator.sizeHigh], limits,
        reason: 'template_comparator.json size_check.limits');
    expect(WideBaseline.threshold, (wg['threshold'] as num).toDouble(),
        reason: 'wide_baseline_golden.json threshold');
    expect(TemplateComparator.threshold, (cg['threshold'] as num).toDouble(),
        reason: 'template_comparator_golden.json threshold');
    expect([TemplateComparator.sizeLow, TemplateComparator.sizeHigh],
        doubles(cg['size_limits']),
        reason: 'template_comparator_golden.json size_limits');
    expect(w['input'] is Map ? (w['input'] as Map)['shape'] : null,
        [1, 1, WideBaseline.templateSamples], reason: 'wide input shape');
    expect(c['input'] is Map ? (c['input'] as Map)['shape'] : null,
        [1, 2, TemplateComparator.window], reason: 'comparator input shape');
  });

  test('WideBaseline on its own: wide_baseline_golden.json', () {
    final g = readJson(wideGoldenFile);
    final tolerance = ((golden['tolerances'] as Map)['p'] as num).toDouble();
    expect(g['output_order'], ['p_wide'], reason: 'output_order');
    final wc = (g['cases'] as List).cast<Map<String, dynamic>>();
    expect(wc.length, 17, reason: 'cases');
    var worst = 0.0, at = '', wide = 0, values = 0;
    for (var i = 0; i < wc.length; i++) {
      final what = 'case $i (${wc[i]['label']})';
      final input = WideBaseline.prep(doubles(wc[i]['template_wide']));
      final want = doubles((wc[i]['input'] as List).single);
      values += want.length;
      expect(firstOff(input, want), -1, reason: '$what: input');
      final expected = ((wc[i]['expected'] as List).single as num).toDouble();
      final p = wideBaseline.run(input);
      expect(p.isFinite, isTrue, reason: '$what: p $p');
      final d = (p - expected).abs();
      if (d > worst) {
        worst = d;
        at = '$what: $p, expected $expected';
      }
      expect(d, lessThanOrEqualTo(tolerance),
          reason: '$what: $p, expected $expected');
      expect(WideBaseline.isWide(p), wc[i]['wide'], reason: '$what: wide');
      if (WideBaseline.isWide(p)) wide++;
    }
    expect(wide, 7, reason: 'wide');
    // ignore: avoid_print
    print('WideBaseline on its own: ${wc.length} cases, input the same in '
        '$values values, wide in $wide; largest |p - expected| '
        '${worst.toStringAsExponential(2)}${at.isEmpty ? '' : ' at $at'} '
        '(tolerance $tolerance)');
  });

  test('TemplateComparator on its own: template_comparator_golden.json', () {
    final g = readJson(comparatorGoldenFile);
    final tolerance = ((golden['tolerances'] as Map)['p'] as num).toDouble();
    expect(g['output_order'], ['p_ventricular'], reason: 'output_order');
    final cc = (g['cases'] as List).cast<Map<String, dynamic>>();
    expect(cc.length, 21, reason: 'cases');
    var worst = 0.0, at = '', worstRatio = 0.0;
    var unlike = 0, plausible = 0, values = 0;
    // the case whose expected p is nearest the threshold, on its own
    var nearest = double.infinity, nearestDiff = 0.0, nearestAt = '';
    for (var i = 0; i < cc.length; i++) {
      final what = 'case $i (${cc[i]['label']}, ${cc[i]['why']})';
      final beat = doubles(cc[i]['beat']);
      final tpl = doubles(cc[i]['template_wide']);
      final (:input, :shift) = TemplateComparator.pairInputs(beat, tpl);
      expect(shift, cc[i]['shift'], reason: '$what: shift');
      final want = [for (final ch in cc[i]['input'] as List) ...doubles(ch)];
      values += want.length;
      expect(firstOff(input, want), -1, reason: '$what: input');
      final ratio = TemplateComparator.sizeRatio(beat, tpl);
      final rd = (ratio - (cc[i]['size_ratio'] as num).toDouble()).abs();
      if (rd > worstRatio) worstRatio = rd;
      expect(rd, lessThanOrEqualTo(1e-12), reason: '$what: size_ratio $ratio');
      expect(TemplateComparator.plausible(ratio), cc[i]['plausible'],
          reason: '$what: plausible');
      if (TemplateComparator.plausible(ratio)) plausible++;
      final expected = ((cc[i]['expected'] as List).single as num).toDouble();
      final p = comparator.run(input);
      expect(p.isFinite, isTrue, reason: '$what: p $p');
      final d = (p - expected).abs();
      if (d > worst) {
        worst = d;
        at = '$what: $p, expected $expected';
      }
      final off = (expected - TemplateComparator.threshold).abs();
      if (off < nearest) {
        nearest = off;
        nearestDiff = d;
        nearestAt = '$what: $p, expected $expected';
      }
      expect(d, lessThanOrEqualTo(tolerance),
          reason: '$what: $p, expected $expected');
      expect(TemplateComparator.isUnlike(p), cc[i]['unlike'],
          reason: '$what: unlike');
      if (TemplateComparator.isUnlike(p)) unlike++;
    }
    expect(unlike, 11, reason: 'unlike');
    expect(plausible, 19, reason: 'plausible');
    // ignore: avoid_print
    print('TemplateComparator on its own: ${cc.length} cases, shift and '
        'input the same in $values values, unlike in $unlike, plausible in '
        '$plausible; largest |p - expected| ${worst.toStringAsExponential(2)}'
        '${at.isEmpty ? '' : ' at $at'} (tolerance $tolerance); the case '
        '${nearest.toStringAsExponential(2)} from the threshold: |p - '
        'expected| ${nearestDiff.toStringAsExponential(2)} at $nearestAt; '
        'largest |size_ratio - expected| ${worstRatio.toStringAsExponential(2)}');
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
      final windower = BeatWindower();
      final windows = <BeatWindow>[];
      final shocker = ShockableWindower();
      final shockWindows = <BeatWindow>[];
      final rhythmer = RhythmWindower();
      final rhythmWindows = <BeatWindow>[];
      void take(Float64List y) {
        filtered.addAll(y);
        frames.addAll(framer.push(y));
        windows.addAll(windower.push(y));
        shockWindows.addAll(shocker.push(y));
        rhythmWindows.addAll(rhythmer.push(y));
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
      final p5 = [for (final r in gateRows) r[1] as double];
      final beatRows = [for (final w in windows) _beatRow(beat, w, p5, fs)];
      // [first, end) runs of packets with a lead off, as the app has them
      // from the LEAD characteristic
      final offRuns = [
        for (final r in c['lead_off_packets'] as List)
          [(r as List)[0] as int, r[1] as int],
      ];
      final shockRows = [
        for (final w in shockWindows)
          _shockRow(shockable, namer, w, p5, offRuns, fs),
      ];
      final rhythmRows = [
        for (final w in rhythmWindows) _rhythmRow(rhythm, w, p5, offRuns, fs),
      ];

      port[name] = {
        'decoded': {'samples': ai.count, 'mv': decoded},
        'filter': [
          for (var i = 0; i < filtered.length; i += every) filtered[i],
        ],
        'gate': gateRows,
        'beat': beatRows,
        'shockable': shockRows,
        'rhythm': rhythmRows,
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
      // 10. one beat row for every 20 s window ending on the 10 s grid, as
      //     many as the golden file has, at the same t; each window is the
      //     filtered samples [start, end), bit for bit
      const w = BeatWindower.windowSamples, st = BeatWindower.strideSamples;
      final expectedBeat = (c['expected'] as Map)['beat'] as List;
      expect(windows.length, ai.count < w ? 0 : (ai.count - w) ~/ st + 1,
          reason: 'beat rows');
      expect(beatRows.length, expectedBeat.length,
          reason: "beat rows, the golden file's");
      for (var k = 0; k < windows.length; k++) {
        expect(windows[k].start, k * st, reason: 'beat window $k: start');
        expect(windows[k].end, k * st + w, reason: 'beat window $k: end');
        expect(beatRows[k]['t'], (expectedBeat[k] as Map)['t'],
            reason: "beat row $k: t, the golden file's");
        expect(
            _firstDifference(windows[k].samples,
                Float64List.sublistView(perPacket, k * st, k * st + w)),
            -1,
            reason: 'beat window $k: first sample not the filtered one');
      }
      // 11. every mean finite (port.json writes one that is not as null);
      //     the margin there only when the model ran, and finite then
      for (var k = 0; k < beatRows.length; k++) {
        final r = beatRows[k];
        final mean = r['mean'] as double?;
        final margin = r['margin'] as double?;
        expect(mean != null && mean.isFinite, isTrue,
            reason: 'beat row $k: mean $mean');
        expect(margin != null, r['usable'],
            reason: 'beat row $k: margin $margin, usable ${r['usable']}');
        expect(margin == null || margin.isFinite, isTrue,
            reason: 'beat row $k: margin $margin');
      }
      // 12. the beat windows the same to the bit whatever the size of each
      //     push: the filtered samples 37 at a time, then the whole case on
      //     the same BeatWindower after reset()
      for (final size in [37, perPacket.length]) {
        windower.reset();
        final refed = <BeatWindow>[];
        for (var at = 0; at < perPacket.length; at += size) {
          refed.addAll(windower.push(Float64List.sublistView(
              perPacket, at, math.min(at + size, perPacket.length))));
        }
        expect(refed.length, windows.length,
            reason: '$size at a time: beat windows');
        for (var k = 0; k < windows.length; k++) {
          expect(refed[k].start, windows[k].start,
              reason: '$size at a time: beat window $k start');
          expect(_firstDifference(refed[k].samples, windows[k].samples), -1,
              reason: '$size at a time: beat window $k, first value that '
                  'differs');
        }
      }
      // 13. one ShockableNet row for every 5 s window ending on the 2.5 s
      //     grid, as many as the golden file has, at the same t; each
      //     window is the filtered samples [start, end), bit for bit; p
      //     and mean finite; p_vt the namer's (finite, 0 to 1) where p
      //     reaches DecisionConfig.shockThreshold, else null; normalize64
      //     to float32 is normalize, bit for bit
      const sw = ShockableWindower.windowSamples;
      const ss = ShockableWindower.strideSamples;
      final expectedShock = (c['expected'] as Map)['shockable'] as List;
      expect(shockWindows.length,
          ai.count < sw ? 0 : (ai.count - sw) ~/ ss + 1,
          reason: 'shockable rows');
      expect(shockRows.length, expectedShock.length,
          reason: "shockable rows, the golden file's");
      for (var k = 0; k < shockWindows.length; k++) {
        expect(shockWindows[k].start, k * ss,
            reason: 'shockable window $k: start');
        expect(shockWindows[k].end, k * ss + sw,
            reason: 'shockable window $k: end');
        expect(shockRows[k]['t'], (expectedShock[k] as Map)['t'],
            reason: "shockable row $k: t, the golden file's");
        expect(
            _firstDifference(shockWindows[k].samples,
                Float64List.sublistView(perPacket, k * ss, k * ss + sw)),
            -1,
            reason: 'shockable window $k: first sample not the filtered one');
        final p = shockRows[k]['p'] as double;
        final mean = shockRows[k]['mean'] as double?;
        expect(p.isFinite, isTrue, reason: 'shockable row $k: p $p');
        expect(mean != null && mean.isFinite, isTrue,
            reason: 'shockable row $k: mean $mean');
        final pVt = shockRows[k]['p_vt'] as double?;
        if (p >= const DecisionConfig().shockThreshold) {
          expect(pVt != null && pVt.isFinite && pVt >= 0 && pVt <= 1, isTrue,
              reason: 'shockable row $k: p $p, p_vt $pVt');
        } else {
          expect(pVt, isNull, reason: 'shockable row $k: p $p, p_vt');
        }
        final z32 = Uint32List.view(
            GateFramer.normalize(shockWindows[k].samples).buffer);
        final z64 = Uint32List.view(Float32List.fromList(
                GateFramer.normalize64(shockWindows[k].samples))
            .buffer);
        var firstOff = -1;
        for (var j = 0; j < z32.length && firstOff < 0; j++) {
          if (z32[j] != z64[j]) firstOff = j;
        }
        expect(firstOff, -1,
            reason: 'shockable window $k: first value where normalize64 '
                'to float32 is not normalize');
      }
      // 14. one RhythmNet row for every 30 s window ending on the 15 s
      //     grid, as many as the golden file has, at the same t; each
      //     window is the filtered samples [start, end), bit for bit; the
      //     three probabilities and mean finite
      const rw = RhythmWindower.windowSamples;
      const rs = RhythmWindower.strideSamples;
      final expectedRhythm = (c['expected'] as Map)['rhythm'] as List;
      expect(rhythmWindows.length,
          ai.count < rw ? 0 : (ai.count - rw) ~/ rs + 1,
          reason: 'rhythm rows');
      expect(rhythmRows.length, expectedRhythm.length,
          reason: "rhythm rows, the golden file's");
      for (var k = 0; k < rhythmWindows.length; k++) {
        expect(rhythmWindows[k].start, k * rs,
            reason: 'rhythm window $k: start');
        expect(rhythmWindows[k].end, k * rs + rw,
            reason: 'rhythm window $k: end');
        expect(rhythmRows[k]['t'], (expectedRhythm[k] as Map)['t'],
            reason: "rhythm row $k: t, the golden file's");
        expect(
            _firstDifference(rhythmWindows[k].samples,
                Float64List.sublistView(perPacket, k * rs, k * rs + rw)),
            -1,
            reason: 'rhythm window $k: first sample not the filtered one');
        final p = rhythmRows[k]['p'] as List<double>;
        final mean = rhythmRows[k]['mean'] as double?;
        expect(p.length == 3 && p.every((v) => v.isFinite), isTrue,
            reason: 'rhythm row $k: p $p');
        expect(mean != null && mean.isFinite, isTrue,
            reason: 'rhythm row $k: mean $mean');
      }
    });
  }

  // 7-4: patch-on, which version 1 runs in AiSignal only: each case's
  // packets read by the app's parser (EcgPacket.unpack, AiInput.mvPerCount),
  // their samples to the timeline in order, 8 at a time, with the lead
  // status of lead_off_packets (AiTimeline.push, 8-5), with the app's
  // models (app_golden.py answers: the reference on the packets' samples,
  // 8 at a time with their lead status, no gap). Its record goes to
  // port.json's patch_on and must be the golden file's in every key,
  // tracker_template too (the SVT tracker's, 7-7b), within munji-ai's
  // check.
  //
  // 7-7b and 8-5: the same run's fast_narrow rows and rate rows, and an
  // AiCalls on it: the decision layer's calls, alerts (at included),
  // recording requests and report, to port.json, each the golden file's as
  // munji-ai's compare checks it (calls_check.dart callsDiffs).
  //
  // 7-5: the comparator's rows from the same run go to port.json's
  // comparator and must be the golden file's: the same rows, t and peaks,
  // p within 1e-4, unlike and plausible the same. Each comparator input is
  // counted and checked finite (G6); each case's comparator is then run
  // again on the same cuts and timed.
  var cmpInputs = 0, cmpNotFinite = 0;
  final AiModels models = (
    gate: (f) => gate.run(f),
    beat: (w) => beat.run(w),
    shockable: (w) => shockable.run(w),
    rhythm: (w) => rhythm.run(w),
    pVt: (z) => namer.pVt(z),
    wide: (t) => wideBaseline.run(t),
    comparator: (x) {
      cmpInputs++;
      if (x.any((v) => !v.isFinite)) cmpNotFinite++;
      return comparator.run(x);
    },
  );
  final patchOnOf = <String, Map<String, Object?>>{};
  final comparatorOf = <String, List<Map<String, Object?>>>{};
  var maxDp = 0.0, againDp = 0.0;
  var rateExempt = 0;
  var rateMaxMean = 0.0;
  final callMs = <double>[], pairMs = <double>[], runMs = <double>[];
  final windowMs = <double>[];
  for (final c in cases) {
    final name = c['name'] as String;

    test('AiSignal and AiCalls (7-4, 7-5, 7-7b, 8-5): $name', () {
      final bytes = base64.decode(c['packets_b64'] as String);
      final offRuns = [
        for (final r in c['lead_off_packets'] as List)
          [(r as List)[0] as int, r[1] as int],
      ];
      final calls = AiCalls();
      final sig = AiSignal(models, calls: calls);
      var k = 0;
      for (var at = 0; at < bytes.length; at += packetBytes) {
        final notification = Uint8List.sublistView(
            bytes, at, math.min(at + packetBytes, bytes.length));
        final u = notification.length == packetBytes
            ? EcgPacket.unpack(notification)
            : null;
        // a notification the parser refuses, as the case's test counts
        if (u == null) continue;
        sig.timeline.push(
            Float64List.fromList(
                [for (final v in u.samples) v * AiInput.mvPerCount]),
            leadOff: offRuns.any((r) => r[0] <= k && k < r[1]));
        k++;
      }
      sig.finish();
      final expected = c['expected'] as Map;
      expect(sig.timeline.gaps, isEmpty, reason: 'gaps');
      expect(sig.timeline.samples, (expected['decoded'] as Map)['samples'],
          reason: 'samples');
      expect(sig.patchOns, isEmpty, reason: 'one measurement');
      final got = sig.patchOn.toJson();
      patchOnOf[name] = got;
      (port[name] ??= <String, dynamic>{})['patch_on'] = got;
      final want = expected['patch_on'] as Map;
      expect(goldenClose(want, got, patchOnTolerance), isTrue,
          reason: 'patch_on: $got, expected $want');

      // 7-5: the comparator
      final rows = [for (final r in sig.comparatorRows) comparatorJson(r)];
      comparatorOf[name] = rows;
      port[name]!['comparator'] = rows;
      final d = comparatorDiffs(expected['comparator'] as List, rows);
      maxDp = math.max(maxDp, d.maxDp);
      expect(d.diffs, isEmpty, reason: 'comparator');
      expect(rows.isEmpty, sig.tplWide == null, reason: 'rows and tplWide');

      // 7-7b and 8-5: fast_narrow, rate and the decision layer's stages
      port[name]!.addAll({
        'fast_narrow': [
          for (final r in sig.fastNarrowRows)
            {
              't': r.t,
              'kind': r.kind,
              'usable': r.usable,
              'lead_off': r.leadOff,
            },
        ],
        'rate': rateRows(sig.rateRows),
        'calls': callRows(calls.calls),
        // version 1's alert rows: [t, kind, severity, source, at]
        'alerts': [for (final a in callAlertRows(calls)) a.sublist(0, 5)],
        'recordings': recordingRows(calls.recordings),
        'report': calls.report(),
      });
      final tol = golden['tolerances'] as Map;
      final timeTol = (tol['time_s'] as num).toDouble();
      final wantFn = (expected['fast_narrow'] as List).cast<Map>();
      final gotFn = (port[name]!['fast_narrow'] as List).cast<Map>();
      expect(
          gotFn.length == wantFn.length &&
              [
                for (var j = 0; j < gotFn.length; j++)
                  !goldenOff(wantFn[j]['t'], gotFn[j]['t'], timeTol) &&
                      gotFn[j]['kind'] == wantFn[j]['kind'] &&
                      gotFn[j]['usable'] == wantFn[j]['usable'] &&
                      gotFn[j]['lead_off'] == wantFn[j]['lead_off'],
              ].every((ok) => ok),
          isTrue,
          reason: 'fast_narrow: $gotFn, expected $wantFn');
      final cd = callsDiffs(expected, port[name]!,
          tol: timeTol, nearLine: (tol['near_line'] as num).toDouble());
      rateExempt += cd.exempt;
      if (cd.maxMean > rateMaxMean) rateMaxMean = cd.maxMean;
      expect(cd.diffs, isEmpty, reason: 'the calls stages');
      // the time: each beat once, in its first window, as the cache does
      final tpl = sig.tplWide;
      if (tpl == null) return;
      final x = sig.filtered;
      final seen = <int>{};
      for (final r in sig.comparatorRows) {
        var ms = 0.0, any = false;
        for (final b in r.beats) {
          if (!seen.add(b.peak)) continue;
          any = true;
          final all = Stopwatch()..start();
          final cut = Float64List.sublistView(
              x, b.peak - AiSignal.cutBefore, b.peak + AiSignal.cutAfter);
          final pair = Stopwatch()..start();
          final input = TemplateComparator.pairInputs(cut, tpl).input;
          pair.stop();
          TemplateComparator.plausible(TemplateComparator.sizeRatio(cut, tpl));
          final run = Stopwatch()..start();
          final p = comparator.run(input);
          run.stop();
          all.stop();
          againDp = math.max(againDp, (p - b.p).abs());
          final one = all.elapsedMicroseconds / 1000;
          callMs.add(one);
          pairMs.add(pair.elapsedMicroseconds / 1000);
          runMs.add(run.elapsedMicroseconds / 1000);
          ms += one;
        }
        if (any) windowMs.add(ms);
      }
    });
  }

  test('patch_on: the records of every case (7-4, 7-7b)', () {
    var found = 0, wide = 0, pWave = 0;
    final noTracker = <String>[];
    for (final MapEntry(key: name, value: r) in patchOnOf.entries) {
      if (r['found'] == true) found++;
      if (r['wide'] == true) wide++;
      if (r['p_wave'] == true) pWave++;
      if (!r.containsKey('tracker_template')) noTracker.add(name);
    }
    // ignore: avoid_print
    print('patch_on: ${patchOnOf.length} cases, found $found, wide $wide, '
        'p_wave $pWave, tracker_template '
        '${patchOnOf.length - noTracker.length} (none in $noTracker)');
    if (only.isEmpty) {
      expect([patchOnOf.length, found, wide, pWave], [17, 15, 1, 14]);
      expect(noTracker..sort(), ['cinc/a103l', 'cinc/a142s']);
      expect(patchOnOf['cinc/b124s']!['wide'], isTrue);
    }
  });

  test('comparator: the rows of every case (7-5)', () {
    // rows, beats (each once), unlike, not plausible: limit A of 7-5
    const table = <String, List<int>>{
      'synthetic/clean': [27, 311, 0, 0],
      'synthetic/vf': [27, 391, 141, 0],
      'synthetic/af': [53, 718, 0, 0],
      'synthetic/asystole': [17, 183, 0, 0],
      'synthetic/brady': [29, 263, 0, 0],
      'synthetic/profound': [29, 244, 0, 0],
      'synthetic/svt': [29, 480, 0, 0],
      'synthetic/svt_jitter': [29, 486, 0, 0],
      'synthetic/pvc': [33, 380, 105, 0],
      'synthetic/noise': [23, 263, 61, 7],
      'synthetic/lead_off': [21, 208, 2, 0],
      'synthetic/wct': [23, 322, 128, 0],
      'synthetic/small': [9, 101, 0, 0],
      'cinc/a142s': [0, 0, 0, 0],
      'cinc/b124s': [27, 223, 0, 0],
      'cinc/a103l': [0, 0, 0, 0],
      'fantasia/f1o02': [27, 256, 0, 0],
    };
    final total = [0, 0, 0, 0];
    var inRows = 0;
    for (final MapEntry(key: name, value: rows) in comparatorOf.entries) {
      final n = comparatorCounts(rows);
      final got = [n.rows, n.beats, n.unlike, n.notPlausible];
      // ignore: avoid_print
      print('comparator $name: rows ${n.rows}, beats ${n.beats} '
          '(${n.inRows} in the rows), unlike ${n.unlike}, '
          'not plausible ${n.notPlausible}');
      if (table.containsKey(name)) expect(got, table[name], reason: name);
      for (var k = 0; k < 4; k++) {
        total[k] += got[k];
      }
      inRows += n.inRows;
    }
    double median(List<double> v) {
      final s = [...v]..sort();
      return s.isEmpty ? double.nan : s[s.length ~/ 2];
    }

    double most(List<double> v) => v.isEmpty ? double.nan : v.reduce(math.max);
    String ms(double v) => v.toStringAsFixed(3);
    // ignore: avoid_print
    print('comparator: ${comparatorOf.length} cases, rows ${total[0]}, '
        'beats ${total[1]} ($inRows in the rows), unlike ${total[2]}, '
        'not plausible ${total[3]}; largest |p - golden p| $maxDp; '
        'inputs $cmpInputs, not finite $cmpNotFinite; '
        'run again: largest |p - p| $againDp');
    // ignore: avoid_print
    print('comparator time (ms): one call (the cut, pairInputs, sizeRatio, '
        'run) median ${ms(median(callMs))}, longest ${ms(most(callMs))} '
        '(${callMs.length} calls); pairInputs median '
        '${ms(median(pairMs))}, longest ${ms(most(pairMs))}; run median '
        '${ms(median(runMs))}, longest ${ms(most(runMs))}; a beat window '
        '(its new beats) median ${ms(median(windowMs))}, longest '
        '${ms(most(windowMs))} (${windowMs.length} windows with a new beat)');
    expect(cmpInputs, greaterThan(0), reason: 'comparator inputs');
    expect(cmpNotFinite, 0, reason: 'comparator inputs not finite (G6)');
    if (only.isEmpty) {
      expect(comparatorOf.length, 17, reason: 'cases');
      expect(total, [403, 4829, 437, 7], reason: 'the totals');
      expect(inRows, 8206, reason: 'beats in the rows');
    }
  });

  callsSummary(
    port,
    cases,
    title: 'calls: every case (8-5)',
    table: _callsTableV1,
    totals: (
      calls: 5575,
      held: 111,
      byName: null,
      alerts: 14,
      recordings: 17,
      cases: 17,
    ),
    rate: () => (exempt: rateExempt, maxMean: rateMaxMean),
    only: only,
  );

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
  return filteredOf;
}

/// 8-5 B: each case's alerts (kind, t, at), written before the first run
/// (the golden file of munji-ai 4da96f1): version 2's for the first 13 cases
/// and the 4 real ones, but synthetic/lead_off (no gap here: a lead off on
/// the samples that came), check_patch at 130 (134) and 262 calls. Calls
/// and recordings per case are not stated (null), only their totals.
/// Result (19 December 2026): every case's alerts as here, synthetic/lead_off
/// 262 calls, and the totals.
const _callsTableV1 = <String, CallsExpected>{
  'synthetic/clean': (calls: null, alerts: [], recordings: null),
  'synthetic/vf':
      (calls: null, alerts: [('VF/VT', 132.5, 136.5)], recordings: null),
  'synthetic/af':
      (calls: null, alerts: [('AF/AFL', 180.0, 184.0)], recordings: null),
  'synthetic/asystole': (
    calls: null,
    alerts: [('pause', 125.0, 129.0), ('asystole', 127.5, 131.5)],
    recordings: null,
  ),
  'synthetic/brady': (
    calls: null,
    alerts: [('sustained_bradycardia', 147.5, 164.0)],
    recordings: null,
  ),
  'synthetic/profound': (
    calls: null,
    alerts: [
      ('sustained_bradycardia', 142.5, 164.0),
      ('profound_bradycardia', 147.5, 164.0),
    ],
    recordings: null,
  ),
  'synthetic/svt':
      (calls: null, alerts: [('fast_narrow', 170.0, 176.5)], recordings: null),
  'synthetic/svt_jitter': (calls: null, alerts: [], recordings: null),
  'synthetic/pvc': (calls: null, alerts: [], recordings: null),
  'synthetic/noise':
      (calls: null, alerts: [('VF/VT', 135.0, 139.0)], recordings: null),
  'synthetic/lead_off':
      (calls: 262, alerts: [('check_patch', 130.0, 134.0)], recordings: null),
  'synthetic/wct':
      (calls: null, alerts: [('WCT', 157.112, 164.0)], recordings: null),
  'synthetic/small':
      (calls: null, alerts: [('small_signal', 40.0, 44.0)], recordings: null),
  'cinc/a142s':
      (calls: null, alerts: [('pause', 300.0, 300.0)], recordings: null),
  'cinc/b124s':
      (calls: null, alerts: [('AF/AFL', 75.0, 79.0)], recordings: null),
  'cinc/a103l': (calls: null, alerts: [], recordings: null),
  'fantasia/f1o02': (calls: null, alerts: [], recordings: null),
};

/// One beat window's row, as munji-ai's app_reference.py _beat_window and
/// export/app_golden.py answers write it: t (the window's end, s), usable,
/// the beats ([sample from the case's start, class]), mean (the window's
/// mean P(usable)) and margin (the beat model's smallest argmax margin; null
/// when the model did not run). The model runs only on a usable window.
Map<String, Object?> _beatRow(
    BeatSegmenter model, BeatWindow w, List<double> p5, int fs) {
  final judged = BeatPost.judge(p5, w.start, w.end);
  var beats = <List<Object>>[];
  double? margin;
  if (judged.usable) {
    final probs = model.run(GateFramer.normalize(w.samples));
    beats = [
      for (final e
          in BeatPost.events(BeatPost.cleanMask(BeatPost.argmax(probs))))
        [w.start + e.centre, e.name],
    ];
    margin = BeatPost.margin(probs);
  }
  return {
    't': w.end / fs,
    'usable': judged.usable,
    'beats': beats,
    'mean': judged.mean,
    'margin': margin,
  };
}

/// One ShockableNet window's row, as munji-ai's app_reference.py _shockable
/// and export/app_golden.py answers write it: t (the window's end, s), p
/// (P(shockable); the model runs on every window, usable or not), p_vt
/// (the VF/VT namer's P(VT) of the window's float64 z, where p reaches
/// DecisionConfig.shockThreshold; else null), usable and mean (the gate's
/// mean P(usable) against config.GATE_MIN_P["rhythm"]), and lead_off
/// (true when a sample of the window came in a packet with a lead off;
/// version 1 always reports the lead, so never null).
Map<String, Object?> _shockRow(ShockableNet model, VfvtNamer namer,
    BeatWindow w, List<double> p5, List<List<int>> offRuns, int fs) {
  final judged =
      BeatPost.judge(p5, w.start, w.end, line: BeatPost.rhythmLine);
  const k = DeviceConfig.samplesPerPacket;
  final leadOff = offRuns.any((r) => r[0] * k < w.end && r[1] * k > w.start);
  final p = model.run(GateFramer.normalize(w.samples));
  return {
    't': w.end / fs,
    'p': p,
    'p_vt': p >= const DecisionConfig().shockThreshold
        ? namer.pVt(GateFramer.normalize64(w.samples))
        : null,
    'usable': judged.usable,
    'lead_off': leadOff,
    'mean': judged.mean,
  };
}

/// One RhythmNet window's row, as munji-ai's app_reference.py _rhythm and
/// export/app_golden.py answers write it: t (the window's end, s), p
/// ([P(NSR), P(AF), P(OTHER)]; the model runs on every window, usable or
/// not), usable and mean (the gate's mean P(usable) over the window's 6
/// blocks against config.GATE_MIN_P["rhythm"]), and lead_off (true when
/// a sample of the window came in a packet with a lead off; version 1
/// always reports the lead, so never null).
Map<String, Object?> _rhythmRow(RhythmNet model, BeatWindow w,
    List<double> p5, List<List<int>> offRuns, int fs) {
  final judged =
      BeatPost.judge(p5, w.start, w.end, line: BeatPost.rhythmLine);
  const k = DeviceConfig.samplesPerPacket;
  final leadOff = offRuns.any((r) => r[0] * k < w.end && r[1] * k > w.start);
  return {
    't': w.end / fs,
    'p': <double>[...model.run(GateFramer.normalize(w.samples))],
    'usable': judged.usable,
    'lead_off': leadOff,
    'mean': judged.mean,
  };
}

/// Beats as the golden files write them: [[sample, class], ...].
List<List<Object>> _beatList(List<BeatEvent> events) =>
    [for (final e in events) [e.centre, e.name]];

/// The same once written as JSON.
bool _sameJson(Object? a, Object? b) => jsonEncode(a) == jsonEncode(b);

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
