import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/ai/ai_calls.dart';
import 'package:munji_app/ai/ai_input.dart';
import 'package:munji_app/ai/ai_signal.dart';
import 'package:munji_app/ai/ai_timeline.dart';
import 'package:munji_app/ai/beat_segmenter.dart';
import 'package:munji_app/ai/decision_layer.dart' show Alert, RecordingRequest;
import 'package:munji_app/ai/fast_narrow.dart' show FastNarrowEvent;
import 'package:munji_app/ai/packet_stream.dart' show PacketStream;
import 'package:munji_app/ai/quality_gate.dart';
import 'package:munji_app/ai/rate_rules.dart'
    show BeatUpdate, Finding, RateReport;
import 'package:munji_app/ai/rhythm_net.dart';
import 'package:munji_app/ai/shockable_net.dart';
import 'package:munji_app/ai/template_comparator.dart';
import 'package:munji_app/ai/vfvt_namer.dart';
import 'package:munji_app/ai/wide_baseline.dart';
import 'package:munji_app/services/device_config.dart';
import 'package:munji_app/services/ecg_packet.dart';

import 'golden_v2_feed.dart' show feedEvents, goldenEventList, standInModels;

/// L1: keeping only what the wear still needs (AiTimeline.trimBefore,
/// AiSignal's keepSignalSec and keepRows), against munji-ai's golden files,
/// version 2 and version 1, with the app's models (fromAsset), fed as the
/// suites feed them (version 2: each event, golden_v2_feed.dart; version 1:
/// each notification's samples with the lead status of its lead_off
/// packets, AiTimeline.push, as golden_v1_suite.dart). Each case runs three
/// times:
///
/// - R: as before (keepSignalSec null, keepRows true): the whole wear;
/// - T: keepSignalSec 0, keepRows true: only what the parts need;
/// - P: keepSignalSec AiSignal.liveKeepSec (180), keepRows false: the
///   app's service.
///
///   flutter test test/ai_port/trim_port_test.dart
///   MUNJI_LONG=1 flutter test test/ai_port/trim_port_test.dart
///
/// MUNJI_GOLDEN_V2  version 2's golden file (default: munji-ai beside this
///                  repository's folder, as app_golden_v2_port_test.dart)
/// MUNJI_GOLDEN     version 1's (default: as app_golden_port_test.dart)
/// MUNJI_LONG       1: the long run (C) too; skipped without it
///
/// A golden file missing: its tests are skipped, with the reason.
///
/// Expected (19 December 2026, L1, from the code at 8f192fc and the golden
/// files' patch-on records, written before the first run):
///
/// - AiTimeline alone: trimBefore never goes backwards, one past samples is
///   an ArgumentError; raw and flags are the kept part; flagAt, flagsOf
///   and anyGap before first are a StateError (anyGap answers true when a
///   kept gap overlaps); with 3 minutes kept the arrays stay 65,536.
///   AiSignal: keepSignalSec NaN, less than 0 or infinite is an
///   ArgumentError; liveKeepSec is 180.
/// - After every event (version 2) or every push (version 1), with n the
///   filtered signal's length: T and P throw no StateError, and the
///   timeline keeps from the filtered signal's first; T holds at most 9,999
///   filtered samples whenever the measurement's patch-on does not search
///   (the rate window, 9,375, and less than a tick, 625); P holds n while n
///   <= 45,000, then 45,000 to 45,624 (less than a tick more), and the
///   capacity of its filtered signal and of its timeline stays 65,536.
/// - Except in the cases whose patch-on never finds the template (it
///   searches up to 268 s and still searches at 300 s): version 2
///   cinc/a142s, cinc/a103l and cinc/t106s; version 1 cinc/a142s and
///   cinc/a103l. There R still searches at the end; in T and in P first
///   stays 0 and they hold 75,000 at the end; P's capacities grow to
///   131,072.
/// - At the end of each case, exactly (==; NaN with NaN): R and T the same
///   in every row list, the beat checks, the patch-on records (patchOn,
///   patchOns, toJson), the SVT trackers (start, given) and the AiCalls
///   outputs (calls, alerts with every field and at, recordings, report());
///   T's filtered, raw and flags R's from T's first on. R and P the same
///   AiCalls outputs; P's row lists, beat checks and trackers empty. The
///   packets the timeline refused: the same in R, T and P.
/// - The totals, the same in R, T and P: version 2 (26 cases) 8,526 calls
///   (119 with held true), 25 alerts, 26 recordings; version 1 (17 cases)
///   5,575 calls (111 with held true), 14 alerts, 17 recordings.
/// - The long run (C, MUNJI_LONG=1, 20 minutes at most): version 1's 17
///   cases one after another in the file's order, three times, each pushed
///   as above with its own lead-off runs: 1,274,992 samples a pass
///   (5,099.968 s), 3,824,976 in all (15,299.904 s). R and P, each with its
///   own AiCalls: calls, alerts, recordings and report() the same (their
///   counts printed, not predicted: no reference run of this input
///   exists). P as above after every push (patch-on finds the template at
///   40 s in synthetic/clean; one measurement, no gap), its capacities
///   65,536 from start to end (65,536 x 17 bytes = 1,114,112 bytes); R's
///   capacities 4,194,304 each (71,303,168 bytes). Both runs' times
///   printed.
///
/// Result (19 December 2026, munji_ai 4da96f1, a macOS computer): every
/// test passed, 48, and the long run skipped without MUNJI_LONG. Every
/// bound held after every step. At the end, T held 9,375 filtered samples
/// (9,996 in synthetic/svt and svt_jitter, whose samples end off the tick
/// grid) and P 45,000 (30,000 in synthetic/small, 120 s), P's capacities
/// 65,536; in the five cases whose patch-on never finds the template, T
/// and P kept from sample 0 and held 75,000, P's capacities 131,072. R, T
/// and P the same as expected; the totals exactly as above in all three.
/// The long run (MUNJI_LONG=1): 3,824,976 samples; R and P the same 17,835
/// calls (778 with held true), 40 alerts and 28 recordings, and the same
/// report; P held 45,000 at the end in 65,536 and 65,536, R's capacities
/// 4,194,304 and 4,194,304; R 36.1 s, P 35.6 s.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized(); // rootBundle, for the models
  final env = Platform.environment;
  final v2File = File(
    env['MUNJI_GOLDEN_V2'] ??
        '../../../munji-ai/exports/app_reference_golden_v2.json',
  );
  final v1File = File(
    env['MUNJI_GOLDEN'] ??
        '../../../munji-ai/exports/app_reference_golden.json',
  );

  _timelineChecks();
  _blockedSearchCheck();

  // the models from the app's assets
  late QualityGate gate;
  late BeatSegmenter beat;
  late ShockableNet shockable;
  late RhythmNet rhythm;
  late VfvtNamer namer;
  late WideBaseline wideBaseline;
  late TemplateComparator comparator;
  final AiModels models = (
    gate: (f) => gate.run(f),
    beat: (w) => beat.run(w),
    shockable: (w) => shockable.run(w),
    rhythm: (w) => rhythm.run(w),
    pVt: (z) => namer.pVt(z),
    wide: (t) => wideBaseline.run(t),
    comparator: (x) => comparator.run(x),
  );
  if (!v2File.existsSync() && !v1File.existsSync()) {
    test(
      'trimming on the golden files',
      () {},
      skip: 'no golden file (set MUNJI_GOLDEN_V2 and MUNJI_GOLDEN)',
    );
    return;
  }
  setUpAll(() async {
    gate = await QualityGate.fromAsset();
    beat = await BeatSegmenter.fromAsset();
    shockable = await ShockableNet.fromAsset();
    rhythm = await RhythmNet.fromAsset();
    namer = await VfvtNamer.fromAsset();
    wideBaseline = await WideBaseline.fromAsset();
    comparator = await TemplateComparator.fromAsset();
  });
  tearDownAll(() {
    gate.close();
    beat.close();
    shockable.close();
    rhythm.close();
    wideBaseline.close();
    comparator.close();
  });

  // ---------------------------------------------------------- version 2
  if (!v2File.existsSync()) {
    test(
      'version 2',
      () {},
      skip: 'no golden file at ${v2File.path} (set MUNJI_GOLDEN_V2)',
    );
  } else {
    final golden2 = jsonDecode(v2File.readAsStringSync()) as Map;
    final cases2 = (golden2['cases'] as List).cast<Map<String, dynamic>>();
    _cases(
      'version 2',
      models,
      {
        for (final c in cases2)
          c['name'] as String: () {
            final input = c['input'] as Map<String, dynamic>;
            final events = goldenEventList(
              base64.decode(input['packets_b64'] as String),
              input['arrivals'] as List,
              input['events'] as List,
            );
            return (AiSignal sig, void Function() after) {
              var refused = 0;
              for (final e in events) {
                refused += feedEvents(sig, [e]);
                after();
              }
              return refused;
            };
          },
      },
      neverFound: const {'cinc/a142s', 'cinc/a103l', 'cinc/t106s'},
      totals: const (calls: 8526, held: 119, alerts: 25, recordings: 26),
    );
  }

  // ---------------------------------------------------------- version 1
  if (!v1File.existsSync()) {
    test(
      'version 1',
      () {},
      skip: 'no golden file at ${v1File.path} (set MUNJI_GOLDEN)',
    );
    return;
  }
  final golden = jsonDecode(v1File.readAsStringSync()) as Map;
  final packetBytes = (golden['input'] as Map)['packet_bytes'] as int;
  final cases = (golden['cases'] as List).cast<Map<String, dynamic>>();
  _cases(
    'version 1',
    models,
    {
      for (final c in cases)
        c['name'] as String: () {
          final pushes = _v1Pushes(c, packetBytes);
          return (AiSignal sig, void Function() after) {
            for (final p in pushes) {
              sig.timeline.push(p.mv, leadOff: p.leadOff);
              after();
            }
            return 0;
          };
        },
    },
    neverFound: const {'cinc/a142s', 'cinc/a103l'},
    totals: const (calls: 5575, held: 111, alerts: 14, recordings: 17),
  );

  _longRun(models, cases, packetBytes, long: env['MUNJI_LONG'] == '1');
}

// ------------------------------------------------------------ the runs

/// A case's input: fed to [sig], [after] called after each event or push;
/// the packets the timeline refused.
typedef _Feed = int Function(AiSignal sig, void Function() after);

typedef _Mode = ({String name, double? keep, bool rows});

const _Mode _r = (name: 'R', keep: null, rows: true);
const _Mode _t = (name: 'T', keep: 0.0, rows: true);
const _Mode _p = (name: 'P', keep: AiSignal.liveKeepSec, rows: false);

typedef _Totals = ({int calls, int held, int alerts, int recordings});

typedef _Run = ({
  AiSignal sig,
  AiCalls calls,
  int refused,
  List<String> broken,
  double seconds,
});

/// One run of a case in [mode]: what it broke of the bounds after each
/// event or push (the first 5).
_Run _run(AiModels models, _Feed feed, _Mode mode, {required bool neverFound}) {
  final calls = AiCalls();
  final sig = AiSignal(
    models,
    calls: calls,
    keepSignalSec: mode.keep,
    keepRows: mode.rows,
  );
  final broken = <String>[];
  var steps = 0, count = 0;
  void after() {
    steps++;
    final problem = _bounds(sig, mode, neverFound: neverFound);
    if (problem != null && count++ < 5) broken.add('step $steps: $problem');
  }

  final clock = Stopwatch()..start();
  final refused = feed(sig, after);
  sig.finish();
  after();
  clock.stop();
  if (count > 5) broken.add('and ${count - 5} more');
  return (
    sig: sig,
    calls: calls,
    refused: refused,
    broken: broken,
    seconds: clock.elapsedMicroseconds / 1e6,
  );
}

/// The bounds of B after an event or a push; null when kept.
String? _bounds(AiSignal sig, _Mode mode, {required bool neverFound}) {
  if (mode.keep == null) return null;
  final held = sig.heldSamples, first = sig.filteredFirst, n = first + held;
  if (sig.timeline.first != first) {
    return 'the timeline keeps from ${sig.timeline.first}, the filtered '
        'signal from $first';
  }
  if (neverFound) {
    return first == 0 ? null : 'first $first';
  }
  if (mode == _t) {
    if (!sig.patchOn.searching && held > 9999) {
      return 'T holds $held with patch-on not searching';
    }
    return null;
  }
  final ok = n <= 45000 ? held == n : held >= 45000 && held <= 45624;
  if (!ok) return 'P holds $held of $n';
  if (sig.capacity != 65536 || sig.timeline.capacity != 65536) {
    return 'P capacity ${sig.capacity} and ${sig.timeline.capacity}';
  }
  return null;
}

/// B on one version's [cases] (name -> its feed, made when its test runs).
void _cases(
  String version,
  AiModels models,
  Map<String, _Feed Function()> cases, {
  required Set<String> neverFound,
  required _Totals totals,
}) {
  final sums = {
    for (final m in [_r, _t, _p]) m.name: _Sum(),
  };
  var ran = 0;
  for (final MapEntry(key: name, value: make) in cases.entries) {
    test('$version $name: R, T and P', () {
      final feed = make();
      final never = neverFound.contains(name);
      final r = _run(models, feed, _r, neverFound: never);
      final t = _run(models, feed, _t, neverFound: never);
      final p = _run(models, feed, _p, neverFound: never);
      for (final (mode, run) in [(_r, r), (_t, t), (_p, p)]) {
        sums[mode.name]!.add(run.calls);
      }
      ran++;
      // ignore: avoid_print
      print(
        '$version $name: ${r.calls.calls.length} calls, '
        '${r.calls.alerts.length} alerts, '
        '${r.calls.recordings.length} recordings; T from '
        '${t.sig.filteredFirst} holding ${t.sig.heldSamples}, P from '
        '${p.sig.filteredFirst} holding ${p.sig.heldSamples} in '
        '${p.sig.capacity} and ${p.sig.timeline.capacity}; '
        'R ${r.seconds.toStringAsFixed(2)} s, '
        'T ${t.seconds.toStringAsFixed(2)} s, '
        'P ${p.seconds.toStringAsFixed(2)} s',
      );

      expect(t.broken, isEmpty, reason: 'T after each step');
      expect(p.broken, isEmpty, reason: 'P after each step');
      expect(r.sig.patchOn.searching, never, reason: 'R searches at the end');
      if (never) {
        for (final run in [t, p]) {
          expect(run.sig.filteredFirst, 0);
          expect(run.sig.heldSamples, 75000);
        }
        expect(p.sig.capacity, 131072);
        expect(p.sig.timeline.capacity, 131072);
      }
      expect([t.refused, p.refused], [r.refused, r.refused], reason: 'refused');

      // R and T
      expect(_diff(_rows(r.sig), _rows(t.sig)), isNull, reason: 'T rows');
      expect(_diff(_outputs(r.calls), _outputs(t.calls)), isNull);
      final k = t.sig.filteredFirst;
      expect(t.sig.timeline.first, k);
      expect(
        _diff(r.sig.filtered.sublist(k), t.sig.filtered),
        isNull,
        reason: 'T filtered',
      );
      expect(
        _diff(r.sig.timeline.raw.sublist(k), t.sig.timeline.raw),
        isNull,
        reason: 'T raw',
      );
      expect(
        _diff(r.sig.timeline.flags.sublist(k), t.sig.timeline.flags),
        isNull,
        reason: 'T flags',
      );

      // R and P
      expect(_diff(_outputs(r.calls), _outputs(p.calls)), isNull);
      final empty = _rows(p.sig)
        ..remove('patch_on')
        ..remove('patch_ons');
      expect(empty.values.every((v) => (v as List).isEmpty), isTrue);
    });
  }

  test('$version: the totals in R, T and P', () {
    expect(ran, cases.length, reason: 'every case ran');
    for (final MapEntry(key: mode, value: s) in sums.entries) {
      // ignore: avoid_print
      print(
        '$version $mode: ${s.calls} calls (${s.held} held), ${s.alerts} '
        'alerts, ${s.recordings} recordings',
      );
      expect(
        (
          calls: s.calls,
          held: s.held,
          alerts: s.alerts,
          recordings: s.recordings,
        ),
        totals,
        reason: mode,
      );
    }
  });
}

class _Sum {
  int calls = 0, held = 0, alerts = 0, recordings = 0;

  void add(AiCalls c) {
    calls += c.calls.length;
    held += c.calls.where((x) => x.held == true).length;
    alerts += c.alerts.length;
    recordings += c.recordings.length;
  }
}

/// Version 1's pushes of a case, as golden_v1_suite.dart pushes them: each
/// notification the parser reads, its samples in mV, with the lead status
/// of the case's lead_off_packets.
List<({Float64List mv, bool leadOff})> _v1Pushes(
  Map<String, dynamic> c,
  int packetBytes,
) {
  final bytes = base64.decode(c['packets_b64'] as String);
  final offRuns = [
    for (final r in c['lead_off_packets'] as List)
      [(r as List)[0] as int, r[1] as int],
  ];
  final out = <({Float64List mv, bool leadOff})>[];
  var k = 0;
  for (var at = 0; at < bytes.length; at += packetBytes) {
    final notification = Uint8List.sublistView(
      bytes,
      at,
      math.min(at + packetBytes, bytes.length),
    );
    final u = notification.length == packetBytes
        ? EcgPacket.unpack(notification)
        : null;
    if (u == null) continue;
    out.add((
      mv: Float64List.fromList([
        for (final v in u.samples) v * AiInput.mvPerCount,
      ]),
      leadOff: offRuns.any((r) => r[0] <= k && k < r[1]),
    ));
    k++;
  }
  return out;
}

/// C: version 1's cases one after another, three times, in R and in P.
void _longRun(
  AiModels models,
  List<Map<String, dynamic>> cases,
  int packetBytes, {
  required bool long,
}) {
  test(
    'C. the long run: version 1 three times, R and P',
    () {
      final pushes = [for (final c in cases) ..._v1Pushes(c, packetBytes)];
      int feed(AiSignal sig, void Function() after) {
        for (var pass = 0; pass < 3; pass++) {
          for (final p in pushes) {
            sig.timeline.push(p.mv, leadOff: p.leadOff);
            after();
          }
        }
        return 0;
      }

      final r = _run(models, feed, _r, neverFound: false);
      final p = _run(models, feed, _p, neverFound: false);
      final samples = r.sig.timeline.samples;
      // ignore: avoid_print
      print(
        'long run: $samples samples (${samples / AiSignal.fs} s); R '
        '${r.calls.calls.length} calls '
        '(${r.calls.calls.where((x) => x.held == true).length} held), '
        '${r.calls.alerts.length} alerts, '
        '${r.calls.recordings.length} recordings, '
        '${r.seconds.toStringAsFixed(1)} s, capacity ${r.sig.capacity} and '
        '${r.sig.timeline.capacity}; P ${p.calls.calls.length} calls, '
        '${p.calls.alerts.length} alerts, '
        '${p.calls.recordings.length} recordings, '
        '${p.seconds.toStringAsFixed(1)} s, capacity ${p.sig.capacity} and '
        '${p.sig.timeline.capacity}, holding ${p.sig.heldSamples}',
      );
      expect(samples, 3824976);
      expect(r.sig.patchOn.found, isTrue);
      expect(r.sig.patchOn.t, 40.0);
      expect(r.sig.patchOns, isEmpty, reason: 'one measurement');
      expect(r.sig.timeline.gaps, isEmpty);
      expect(p.broken, isEmpty, reason: 'P after each push');
      expect(p.sig.capacity, 65536);
      expect(p.sig.timeline.capacity, 65536);
      expect(r.sig.capacity, 4194304);
      expect(r.sig.timeline.capacity, 4194304);
      expect(_diff(_outputs(r.calls), _outputs(p.calls)), isNull);
    },
    skip: long ? false : 'the long run: set MUNJI_LONG=1',
    timeout: const Timeout(Duration(minutes: 20)),
  );
}

// ------------------------------------------------------- what is compared

/// Every row list, the beat checks, the patch-on records and the SVT
/// trackers (start, given) of [s], comparable with [_diff].
Map<String, Object?> _rows(AiSignal s) => {
  'gate': [
    for (final r in s.gateRows) [r.start, r.p],
  ],
  'beat': [
    for (final r in s.beatRows)
      [
        r.t,
        r.start,
        r.end,
        r.usable,
        [
          for (final b in r.beats) [b.$1, b.$2],
        ],
        r.mean,
        r.margin,
        r.noData?.name,
      ],
  ],
  'shockable': [
    for (final r in s.shockRows)
      [
        r.t,
        r.start,
        r.end,
        r.p,
        r.pVt,
        r.usable,
        r.leadOff,
        r.mean,
        r.noData?.name,
      ],
  ],
  'rhythm': [
    for (final r in s.rhythmRows)
      [r.t, r.start, r.end, r.p, r.usable, r.leadOff, r.mean, r.noData?.name],
  ],
  'rate': [
    for (final r in s.rateRows)
      [
        r.t,
        r.start,
        r.end,
        r.usable,
        r.leadOff,
        r.mean,
        _canon(r.report),
        r.pWave,
        r.noData?.name,
      ],
  ],
  'comparator': [
    for (final r in s.comparatorRows)
      [
        r.t,
        r.start,
        r.end,
        [
          for (final b in r.beats) [b.peak, b.p, b.unlike, b.plausible],
        ],
        r.noData?.name,
      ],
  ],
  'fast_narrow': [
    for (final r in s.fastNarrowRows)
      [r.t, r.kind, r.usable, r.leadOff, _canon(r.event)],
  ],
  'beat_checks': [for (final u in s.beatChecks) _canon(u)],
  'trackers': [
    for (final r in s.fastNarrowRuns) [r.start, r.given],
  ],
  'patch_on': _canon(s.patchOn.toJson()),
  'patch_ons': [for (final p in s.patchOns) _canon(p.toJson())],
};

/// The AiCalls outputs: calls, alerts (every field and at), recordings and
/// report().
Map<String, Object?> _outputs(AiCalls c) => {
  'calls': [
    for (final x in c.calls) [x.t, x.name, x.held],
  ],
  'alerts': [
    for (final a in c.alerts) [_canon(a.alert), a.at],
  ],
  'recordings': [
    for (final r in c.recordings) [r.at, _canon(r.request)],
  ],
  'report': _canon(c.report()),
};

/// [v] as lists, maps and plain values; a type it does not know is an
/// ArgumentError, so that nothing goes uncompared.
Object? _canon(Object? v) => switch (v) {
  null || bool() || num() || String() => v,
  Enum() => v.name,
  List() => [for (final x in v) _canon(x)],
  Map() => {for (final e in v.entries) '${e.key}': _canon(e.value)},
  (int a, int b) => [a, b],
  (double a, double b) => [a, b],
  RateReport() => [
    v.bpm,
    v.rrSec,
    v.slowRunBpm,
    v.fastRunBpm,
    v.slowSustainedBpm,
    v.fastSustainedBpm,
    v.qrsMs,
    v.qrsClass,
    v.nBeats,
    v.nRejected,
    v.longestGapSec,
    v.unreadableGapSec,
    _canon(v.gapAt),
    v.flat,
    _canon(v.findings),
    v.peaks,
  ],
  Finding() => [v.kind, v.severity, v.value, v.detail],
  BeatUpdate() => [v.t, v.beats, _canon(v.spans), v.finalBefore],
  FastNarrowEvent() => [v.kind, v.t, _canon(v.info)],
  Alert() => [v.t, v.kind, v.severity, v.source, v.detail, _canon(v.evidence)],
  RecordingRequest() => [v.t, v.start, v.end, v.reason, v.shadowName],
  _ => throw ArgumentError('no plain form for ${v.runtimeType}'),
};

/// The first place where [a] and [b] differ, exactly (a double equal to
/// itself, NaN to NaN), or null.
String? _diff(Object? a, Object? b, [String at = '']) {
  if (a is double && b is double) {
    return a == b || (a.isNaN && b.isNaN) ? null : '$at: $a, then $b';
  }
  if (a is List && b is List) {
    if (a.length != b.length) {
      return '$at: ${a.length} items, then ${b.length}';
    }
    for (var i = 0; i < a.length; i++) {
      final d = _diff(a[i], b[i], '$at[$i]');
      if (d != null) return d;
    }
    return null;
  }
  if (a is Map && b is Map) {
    if (a.length != b.length || !a.keys.every(b.containsKey)) {
      return '$at: keys ${a.keys.toList()}, then ${b.keys.toList()}';
    }
    for (final k in a.keys) {
      final d = _diff(a[k], b[k], '$at.$k');
      if (d != null) return d;
    }
    return null;
  }
  if (a.runtimeType != b.runtimeType || a != b) return '$at: $a, then $b';
  return null;
}

// ------------------------------------------------ AiTimeline and AiSignal

/// The timeline's trimming on its own, and AiSignal's keepSignalSec.
void _timelineChecks() {
  Float64List mv(int n, [double v = 0.5]) => Float64List(n)..fillRange(0, n, v);

  test('AiTimeline: trimBefore, the kept part, and reads before it', () {
    final tl = AiTimeline();
    tl.push(mv(1000), leadOff: false);
    tl.push(mv(1000, 0.25), leadOff: true);
    expect(tl.first, 0);
    expect(tl.raw.length, 2000);
    tl.trimBefore(800);
    expect(tl.first, 800);
    tl.trimBefore(500); // never backwards
    expect(tl.first, 800);
    expect(() => tl.trimBefore(2001), throwsArgumentError);
    expect(tl.raw.length, 1200);
    expect(tl.raw[199], 0.5); // sample 999
    expect(tl.raw[200], 0.25); // sample 1000
    expect(tl.flags.length, 1200);
    expect(tl.flagAt(999), 0);
    expect(tl.flagAt(1000), 1);
    expect(tl.flagsOf(990, 1010).length, 20);
    expect(() => tl.flagAt(799), throwsStateError);
    expect(() => tl.flagsOf(799, 900), throwsStateError);
    expect(tl.anyGap(800, 2000), isFalse);
    expect(() => tl.anyGap(799, 2000), throwsStateError);
    tl.trimBefore(2000); // everything: allowed
    expect(tl.raw, isEmpty);
  });

  test('AiTimeline: storage moves before it grows', () {
    final tl = AiTimeline();
    // 3 minutes kept (45,000 samples), 4,000,000 pushed 8 at a time
    for (var n = 0; n < 4000000; n += 8) {
      tl.push(mv(8));
      if (tl.samples > 45000) tl.trimBefore(tl.samples - 45000);
    }
    expect(tl.samples, 4000000);
    expect(tl.first, 4000000 - 45000);
    expect(tl.capacity, 65536);
    expect(tl.raw.length, 45000);
  });

  test('AiSignal: keepSignalSec and liveKeepSec', () {
    final AiModels none = (
      gate: (_) => 1.0,
      beat: (w) => Float32List(w.length * 4),
      shockable: (_) => 0.0,
      rhythm: (_) => Float32List(3),
      pVt: (_) => 0.5,
      wide: (_) => 0.0,
      comparator: (_) => 0.0,
    );
    for (final bad in [double.nan, -1.0, -0.001, double.infinity]) {
      expect(
        () => AiSignal(none, keepSignalSec: bad),
        throwsArgumentError,
        reason: '$bad',
      );
    }
    expect(AiSignal.liveKeepSec, 180.0);
    final sig = AiSignal(none, keepSignalSec: 0.0);
    expect(sig.filteredFirst, 0);
    expect(sig.heldSamples, 0);
    expect(sig.capacity, 65536);
  });
}

// ------------------------------------------------ L1.1: a blocked search

/// L1.1: a patch-on search a gap blocks stays blocked. With the stand-in
/// models (golden_v2_feed.dart), on Bluetooth events built as the stream
/// checks build them (golden_v2_suite.dart's _pkt, copied as
/// [_flatPacket]): connected at 0 s with the leads on; a packet every
/// PacketStream.periodS from 0 s, every sample 0 mV (so patch-on never
/// finds a template), while before 30 s; the link drops at 30 s
/// (disconnected); it comes back at 45 s (connected), with a status byte
/// that has the charging bit, and no more packets; the clock every 0.5 s
/// up to 250 s; then finish(). The timeline gets a bluetooth gap from 30 s
/// to about 43 s (the clock's 2 s margin), over the end of the first
/// search's span (40 s), then an intended gap after it, to the end. Run as
/// R, T and P (L1's three).
///
/// Expected (19 December 2026, L1.1, written before the first run):
///
/// - On the code at d0b7d97, before the fix: R no error; T a StateError
///   from AiTimeline.anyGap at about 85 s, the tick after first (e -
///   9,375) passes the bluetooth gap's end; P one at about 225 s, the tick
///   after first (n - 45,000) passes it. Where each is thrown is printed.
/// - After the fix: no StateError in R, T or P; patch-on 0 searches, still
///   searching at the end; T holds at most 9,999 filtered samples after
///   every event from the first gap on (the first tick after the gap
///   blocks the search); P at most 45,624 after every event; R, T and P the
///   same calls, alerts, recordings and report, exactly.
///
/// Result (19 December 2026, a macOS computer). The timeline's gaps: [7496,
/// 10736) bluetooth (29.984 s to 42.944 s), [10736, 61984) intended.
/// Before the fix (d0b7d97): R no error; T a StateError at the event at
/// 87.5 s, at the tick of 85.0 s (sample 21,250), first 11,250; P one at
/// the event at 227.5 s, at the tick of 225.0 s (sample 56,250), first
/// 10,736; both "sample 0 is trimmed", thrown by AiTimeline.anyGap from
/// PatchOnSearch.tick's missing, in AiSignal._patchOn. After the fix: no
/// StateError; patch-on 0 searches, still searching, in R, T and P; T held
/// 9,484 at the end, P 45,000; R, T and P the same 245 calls, alerts,
/// recordings and report; every bound held.
void _blockedSearchCheck() {
  test('L1.1: a patch-on search a gap blocks stays blocked (R, T, P)', () {
    final events = _blockedSearchEvents();
    final runs =
        <
          String,
          ({AiSignal sig, AiCalls calls, String? error, List<String> broken})
        >{};
    for (final mode in [_r, _t, _p]) {
      final calls = AiCalls();
      final sig = AiSignal(
        standInModels,
        calls: calls,
        keepSignalSec: mode.keep,
        keepRows: mode.rows,
      );
      final broken = <String>[];
      var now = 0.0;
      var gapSeen = false;
      void after(String step) {
        gapSeen = gapSeen || sig.timeline.gaps.isNotEmpty;
        final held = sig.heldSamples;
        if (mode == _t && gapSeen && held > 9999 && broken.length < 5) {
          broken.add('$step: T holds $held');
        }
        if (mode == _p && held > 45624 && broken.length < 5) {
          broken.add('$step: P holds $held');
        }
      }

      String? error;
      try {
        for (final (t, feed) in events) {
          now = t;
          feed(sig.timeline);
          after('the event at $t s');
        }
        sig.finish();
        after('finish');
      } on StateError catch (e, stack) {
        final frames = stack.toString().split('\n').take(6).join('\n    ');
        error =
            'at the event at $now s, tick ${sig.nextTick} '
            '(${sig.nextTick / AiSignal.fs} s), first ${sig.filteredFirst}: '
            '${e.message}\n    $frames';
      }
      runs[mode.name] = (sig: sig, calls: calls, error: error, broken: broken);
      final gaps = [
        for (final g in sig.timeline.gaps)
          '[${g.first}, ${g.end}) ${g.cause.name}',
      ];
      // ignore: avoid_print
      print(
        'L1.1 ${mode.name}: ${error ?? 'no error'}; patch-on '
        '${sig.patchOn.searches} searches, searching '
        '${sig.patchOn.searching}; held ${sig.heldSamples} from '
        '${sig.filteredFirst}; gaps kept $gaps; ${calls.calls.length} calls',
      );
    }
    final r = runs['R']!, t = runs['T']!, p = runs['P']!;
    for (final run in [r, t, p]) {
      expect(run.error, isNull);
      expect(run.sig.patchOn.searches, 0);
      expect(run.sig.patchOn.searching, isTrue);
    }
    expect(t.broken, isEmpty);
    expect(p.broken, isEmpty);
    expect(_diff(_outputs(r.calls), _outputs(t.calls)), isNull);
    expect(_diff(_outputs(r.calls), _outputs(p.calls)), isNull);
  });
}

/// L1.1's events in order, each with its time: ties in the order they
/// happen (connected before lead; at 30 s the link drops before the
/// clock; at 45 s connected, the status, then the clock).
List<(double, void Function(AiTimeline))> _blockedSearchEvents() {
  const p = PacketStream.periodS;
  const charging = 1 << PacketStream.chargingBit;
  final out = <(double, int, void Function(AiTimeline))>[
    (0.0, 0, (tl) => tl.connected(0.0)),
    (0.0, 1, (tl) => tl.lead(0, 0.0)),
    (30.0, 3, (tl) => tl.disconnected(30.0)),
    (45.0, 4, (tl) => tl.connected(45.0)),
    (45.0, 5, (tl) => tl.status(charging, 45.0)),
  ];
  for (var k = 0; (k + 1) * p < 30.0; k++) {
    final t = (k + 1) * p;
    out.add((t, 2, (tl) => tl.packet(_flatPacket(100 + k), t)));
  }
  for (var j = 1; j <= 500; j++) {
    final t = j * 0.5;
    out.add((t, 6, (tl) => tl.clock(t)));
  }
  out.sort((a, b) => a.$1 != b.$1 ? a.$1.compareTo(b.$1) : a.$2 - b.$2);
  return [for (final e in out) (e.$1, e.$3)];
}

/// One packet, sequence [seq], every sample 0 (golden_v2_suite.dart's
/// _pkt with its default value).
Uint8List _flatPacket(int seq) {
  final b = ByteData(DeviceConfig.expectedPacketBytes);
  b.setUint16(0, seq % PacketStream.sequenceMod, Endian.little);
  return b.buffer.asUint8List();
}
