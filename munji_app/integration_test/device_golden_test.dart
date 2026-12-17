import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_litert/native.dart' show Interpreter;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:munji_app/ai/beat_segmenter.dart';
import 'package:munji_app/ai/beat_windows.dart';
import 'package:munji_app/ai/gate_frames.dart';
import 'package:munji_app/ai/quality_gate.dart';
import 'package:munji_app/ai/rhythm_net.dart';
import 'package:munji_app/ai/shockable_net.dart';
import 'package:munji_app/ai/template_comparator.dart';
import 'package:munji_app/ai/vfvt_namer.dart';
import 'package:munji_app/ai/wide_baseline.dart';

import '../test/ai_port/golden_test_timeout.dart' show goldenTestTimeout;
import '../test/ai_port/golden_v1_suite.dart';
import '../test/ai_port/golden_v2_suite.dart';

/// The golden files on a phone: the same tests as the computer's
/// test/ai_port/app_golden_port_test.dart and app_golden_v2_port_test.dart
/// (the same code, from test/ai_port/golden_v1_suite.dart and
/// golden_v2_suite.dart), on the phone's LiteRT and CPU, then each model
/// timed. Steps: integration_test/README.md.
///
/// MUNJI_DEVICE_DIR (a --dart-define) the folder on the phone with munji-ai's
/// exports/ files ([deviceFiles]); port.json, port_v2.json and timing.json
/// are written there.
const String deviceDir = String.fromEnvironment('MUNJI_DEVICE_DIR');

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  deviceGoldenTests(deviceDir);
}

/// munji-ai's exports/ files the phone run reads, under their names there.
const List<String> deviceFiles = [
  'app_reference_golden.json',
  'app_reference_golden_v2.json',
  'quality_gate_golden.json',
  'quality_gate.tflite',
  'beat_segmenter_golden.json',
  'beat_segmenter.tflite',
  'shockable_net_golden.json',
  'shockable_net.tflite',
  'rhythm_net_golden.json',
  'rhythm_net.tflite',
  'vfvt_namer_golden.json',
  'vfvt_namer.json',
  'wide_baseline_golden.json',
  'wide_baseline.json',
  'wide_baseline.tflite',
  'template_comparator_golden.json',
  'template_comparator.json',
  'template_comparator.tflite',
];

/// The files the run writes in the folder.
const List<String> deviceOutputs = ['port.json', 'port_v2.json', 'timing.json'];

/// Every test of the phone run, on the files in [dir]. Also called by a
/// computer's dry run, with a folder there.
void deviceGoldenTests(String dir) {
  // Answers from an earlier run must never be read as this run's.
  if (dir.isNotEmpty) {
    for (final name in deviceOutputs) {
      final f = File('$dir/$name');
      if (f.existsSync()) f.deleteSync();
    }
  }
  final missing = [
    for (final name in deviceFiles)
      if (dir.isEmpty || !File('$dir/$name').existsSync()) name,
  ];

  // A run without the files fails here; it is never a pass with tests
  // skipped.
  test('every file is in MUNJI_DEVICE_DIR', () {
    expect(dir, isNotEmpty, reason: 'no --dart-define=MUNJI_DEVICE_DIR=...');
    expect(missing, isEmpty, reason: 'not in $dir');
  });
  if (missing.isNotEmpty) return;

  // a test may take longer on a phone than package:test's 30 s
  goldenTestTimeout = _long;
  late final Map<String, Float64List> filtered;
  group('version 1', () {
    filtered = goldenV1Tests(GoldenV1Files.inDirectory(dir));
  });
  group('version 2', () {
    goldenV2Tests(GoldenV2Files.inDirectory(dir));
  });
  group('timing', () {
    _timingTest(dir, () => filtered);
  });
}

/// How long each test may take on the phone.
const Timeout _long = Timeout(Duration(minutes: 30));

/// Calls made first and not counted, per model and per measure.
const int _warmUp = 5;

/// How many times each case of the wide-baseline and comparator golden
/// files is timed (17 and 21 cases, too few once each).
const int _rounds = 20;

/// Each model timed per window: invoke alone (the interpreter's invoke, its
/// input set before the clock starts), and the whole step (the
/// preparation and the model's run, as the app calls it). The windows: the
/// filtered samples of version 1's cases (left by its case tests) through
/// the app's framers and windowers; the namer on ShockableNet's windows;
/// the wide-baseline model and the comparator on their golden files' cases,
/// [_rounds] times. Median and p95 (numpy's default, linear) in ms, and
/// every time, written to timing.json.
void _timingTest(String dir, Map<String, Float64List> Function() filtered) {
  test('each model timed per window: timing.json', () async {
    final cases = filtered();
    expect(cases, isNotEmpty, reason: "version 1's case tests left no samples");

    // the windows, as the app makes them
    final blocks = <Float64List>[];
    final beatWindows = <Float64List>[];
    final shockWindows = <Float64List>[];
    final rhythmWindows = <Float64List>[];
    for (final x in cases.values) {
      for (
        var at = 0;
        at + GateFramer.blockSamples <= x.length;
        at += GateFramer.blockSamples
      ) {
        blocks.add(
          Float64List.sublistView(x, at, at + GateFramer.blockSamples),
        );
      }
      beatWindows.addAll([for (final w in BeatWindower().push(x)) w.samples]);
      shockWindows.addAll([
        for (final w in ShockableWindower().push(x)) w.samples,
      ]);
      rhythmWindows.addAll([
        for (final w in RhythmWindower().push(x)) w.samples,
      ]);
    }
    final wide = _cases('$dir/wide_baseline_golden.json');
    final templates = [
      for (var r = 0; r < _rounds; r++)
        for (final c in wide) _doubles(c['template_wide']),
    ];
    final comparator = _cases('$dir/template_comparator_golden.json');
    final pairs = [
      for (var r = 0; r < _rounds; r++)
        for (final c in comparator)
          (beat: _doubles(c['beat']), template: _doubles(c['template_wide'])),
    ];

    final gate = await QualityGate.fromAsset();
    final beat = await BeatSegmenter.fromAsset();
    final shockable = await ShockableNet.fromAsset();
    final rhythm = await RhythmNet.fromAsset();
    final namer = await VfvtNamer.fromAsset();
    final wideBaseline = await WideBaseline.fromAsset();
    final templateComparator = await TemplateComparator.fromAsset();
    final models = <String, Object>{};
    try {
      models['gate'] = _model(
        'GateFramer.normalize, QualityGate.run',
        invoke: _timeInvoke(
          await _interpreter(QualityGate.asset),
          blocks,
          GateFramer.normalize,
        ),
        step: _time(blocks, (b) => gate.run(GateFramer.normalize(b))),
      );
      models['beat'] = _model(
        'GateFramer.normalize, BeatSegmenter.run',
        invoke: _timeInvoke(
          await _interpreter(BeatSegmenter.asset),
          beatWindows,
          GateFramer.normalize,
        ),
        step: _time(beatWindows, (w) => beat.run(GateFramer.normalize(w))),
      );
      models['shockable'] = _model(
        'GateFramer.normalize, ShockableNet.run',
        invoke: _timeInvoke(
          await _interpreter(ShockableNet.asset),
          shockWindows,
          GateFramer.normalize,
        ),
        step: _time(
          shockWindows,
          (w) => shockable.run(GateFramer.normalize(w)),
        ),
      );
      models['rhythm'] = _model(
        'GateFramer.normalize, RhythmNet.run',
        invoke: _timeInvoke(
          await _interpreter(RhythmNet.asset),
          rhythmWindows,
          GateFramer.normalize,
        ),
        step: _time(rhythmWindows, (w) => rhythm.run(GateFramer.normalize(w))),
      );
      // no interpreter: its features and a logistic regression in Dart
      models['namer'] = _model(
        "GateFramer.normalize64, VfvtNamer.pVt (on ShockableNet's windows)",
        invoke: null,
        step: _time(shockWindows, (w) => namer.pVt(GateFramer.normalize64(w))),
      );
      models['wide_baseline'] = _model(
        'WideBaseline.prep, WideBaseline.run',
        invoke: _timeInvoke(
          await _interpreter(WideBaseline.asset),
          templates,
          WideBaseline.prep,
        ),
        step: _time(templates, (t) => wideBaseline.run(WideBaseline.prep(t))),
      );
      models['template_comparator'] = _model(
        'TemplateComparator.pairInputs, sizeRatio, run',
        invoke: _timeInvoke(
          await _interpreter(TemplateComparator.asset),
          pairs,
          (p) => TemplateComparator.pairInputs(p.beat, p.template).input,
        ),
        step: _time(pairs, (p) {
          final (:input, shift: _) = TemplateComparator.pairInputs(
            p.beat,
            p.template,
          );
          TemplateComparator.sizeRatio(p.beat, p.template);
          return templateComparator.run(input);
        }),
      );
    } finally {
      gate.close();
      beat.close();
      shockable.close();
      rhythm.close();
      wideBaseline.close();
      templateComparator.close();
    }

    final mode = kReleaseMode
        ? 'release'
        : kProfileMode
        ? 'profile'
        : 'debug';
    final out = File('$dir/timing.json');
    out.writeAsStringSync(
      jsonEncode({
        'mode': mode,
        'litert': Interpreter.version,
        'os': Platform.operatingSystem,
        'os_version': Platform.operatingSystemVersion,
        'processors': Platform.numberOfProcessors,
        'unit': 'ms',
        'warm_up_calls': _warmUp,
        'rounds_of_golden_cases': _rounds,
        'percentiles': "numpy's default (linear)",
        'cases': cases.length,
        'models': models,
      }),
    );
    // ignore: avoid_print
    print('timing ($mode, LiteRT ${Interpreter.version}), ms per window:');
    for (final e in models.entries) {
      final m = e.value as Map<String, Object?>;
      String line(Object? s) => s == null
          ? '-'
          : 'median ${_ms((s as Map)['median'])}, p95 ${_ms(s['p95'])}';
      // ignore: avoid_print
      print(
        '  ${e.key}: ${m['windows']} windows; invoke ${line(m['invoke'])}; '
        'step ${line(m['step'])}',
      );
    }
    // ignore: avoid_print
    print('wrote ${out.path}');
  }, timeout: _long);
}

/// A time in ms, to the microsecond, for the log.
String _ms(Object? v) => (v as double).toStringAsFixed(3);

/// An interpreter of its own on the app's asset, as the models load it.
Future<Interpreter> _interpreter(String asset) async {
  final data = await rootBundle.load(asset);
  return Interpreter.fromBuffer(
    data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
  );
}

/// Each input made ready by [prepare] and set before the clock starts; the
/// interpreter's invoke alone timed, in microseconds. Closes it.
List<double> _timeInvoke<T>(
  Interpreter interpreter,
  List<T> inputs,
  Float32List Function(T) prepare,
) {
  final sw = Stopwatch();
  final times = <double>[];
  try {
    for (var i = -_warmUp; i < inputs.length; i++) {
      final x = prepare(inputs[i < 0 ? 0 : i]);
      interpreter
          .getInputTensor(0)
          .setTo(x.buffer.asUint8List(x.offsetInBytes, x.lengthInBytes));
      sw
        ..reset()
        ..start();
      interpreter.invoke();
      sw.stop();
      if (i >= 0) times.add(sw.elapsedTicks * 1e6 / sw.frequency);
    }
  } finally {
    interpreter.close();
  }
  return times;
}

/// [step] on each input, timed whole, in microseconds.
List<double> _time<T>(List<T> inputs, Object Function(T) step) {
  final sw = Stopwatch();
  final times = <double>[];
  for (var i = -_warmUp; i < inputs.length; i++) {
    final x = inputs[i < 0 ? 0 : i];
    sw
      ..reset()
      ..start();
    step(x);
    sw.stop();
    if (i >= 0) times.add(sw.elapsedTicks * 1e6 / sw.frequency);
  }
  return times;
}

/// One model's entry in timing.json: what the step is, the windows, median
/// and p95 of invoke and of the step in ms, and every time in microseconds.
Map<String, Object?> _model(
  String stepIs, {
  required List<double>? invoke,
  required List<double> step,
}) => {
  'step_is': stepIs,
  'windows': step.length,
  'invoke': invoke == null ? null : _stats(invoke),
  'step': _stats(step),
  'invoke_us': invoke,
  'step_us': step,
};

/// Median and p95 in ms of times in microseconds.
Map<String, double> _stats(List<double> us) {
  final s = [...us]..sort();
  return {'median': _quantile(s, 0.5) / 1000, 'p95': _quantile(s, 0.95) / 1000};
}

/// numpy.quantile's default (method 'linear') on sorted values.
double _quantile(List<double> sorted, double q) {
  final pos = (sorted.length - 1) * q;
  final lo = pos.floor();
  final hi = lo + 1 < sorted.length ? lo + 1 : lo;
  return sorted[lo] + (sorted[hi] - sorted[lo]) * (pos - lo);
}

List<Map<String, dynamic>> _cases(String path) =>
    ((jsonDecode(File(path).readAsStringSync()) as Map)['cases'] as List)
        .cast<Map<String, dynamic>>();

List<double> _doubles(Object? v) => [
  for (final x in v as List) (x as num).toDouble(),
];
