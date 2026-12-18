import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/ai/beat_match.dart' as bm;
import 'package:munji_app/ai/fast_narrow.dart';

/// The SVT tracker on its own (lib/ai/fast_narrow.dart FastNarrowTracker,
/// beat_match.dart match and unlike) against munji-ai
/// (munji_ai/rules/fast_narrow.py FastNarrowTracker; munji_ai 068b3a6), on
/// its golden file, read where it is, never copied here:
///
///   flutter test test/ai_port/fast_narrow_port_test.dart
///
/// MUNJI_FN_GOLDEN  exports/fast_narrow_golden.json: 31 cases, each run
///                  with no template (learnt) and with the learnt one
///                  (given), their events and their trace
/// MUNJI_RE_GOLDEN  exports/rate_engine_golden.json: the app cases' signals
///                  (signal_b64), checked against the golden's sha256
/// (default: munji-ai beside this repository's folder)
///
/// Each run as the golden's: the tracker cases' int16 microvolts / 1000.0,
/// the app cases' signal whole; push_samples (625) at a time from sample 0,
/// then finish(). A given run's template: the golden's learnt template
/// event's (waveform, 250, start, end). Compared exactly: the events (kind,
/// t, info; null as NaN), the trace's decide, learn and end entries, each
/// match entry's samples. Within 1e-12: each match entry's shape and size,
/// the template events' waveforms; the largest difference of each written
/// out.
///
/// A. Every case: the learnt run and the given run, the golden's events and
///    trace; the totals; the template's stretch.
/// B. tracker/svt pushed 250, 37 and 2,500 samples in turn: the golden's
///    learnt events and trace.
/// C. Trace off (null): the golden's learnt events, every case.
/// D. Margins over every beat matched in the learnt runs: how near a shape
///    comes to 0.90 and 0.60 and a size to 0.5 and 2.0 (beat_match.alike
///    and unlike); one within 1e-9 is a failure (the sums' order could
///    decide it). The given runs' nearest too.
/// F. Speed on this computer (debug test run), trace off: the median and
///    the largest time of one push of 625 samples, over every case; the
///    whole run of the longest case (tracker/svt_calm_svt, 233,499
///    samples). Written out.
/// Also: match and unlike on their own, the switches that are off, and the
/// test's own sha256.
///
/// Expected (18 December 2026, written before the first run; the task
/// file's, 7-7a):
///   A. 31 of 31 learnt runs the golden's events and trace: 3,715
///      decisions, 486 fast, 5,027 beats matched; events 29 template, 8
///      alert, 13 report. 29 of 29 given runs the golden's: 3,505 decisions,
///      486 fast; their events the learnt run's without the template event.
///      The template learnt from 0 to 10 s in 29; cinc/a142s and cinc/a103l
///      learn none.
///   B. The golden's events and trace.
///   C. The same events, 31 of 31.
///   D. No shape within 1e-9 of 0.90 or 0.60, no size within 1e-9 of 0.5
///      or 2.0. The golden's nearest: 0.083 (shape to 0.90), 0.154 (shape
///      to 0.60), 0.122 (size to 0.5), 0.495 (size to 2.0).
///   F. Written out.
///
/// Result (18 December 2026, munji_ai 068b3a6, a macOS computer, debug test
/// run; the first run):
///   A. 31 of 31 learnt runs the golden's events and trace: 3,715
///      decisions, 486 fast, 5,027 beats matched; events 29 template, 8
///      alert, 13 report. 29 of 29 given runs the golden's: 3,505
///      decisions, 486 fast; their events the learnt run's without the
///      template event in 29 of 29. The template from 0 to 10 s in 29;
///      cinc/a142s and cinc/a103l none. Largest difference: match shape
///      6.7e-16, match size 0, template waveform 0. As expected.
///   B. The golden's events and trace. As expected.
///   C. 31 of 31 the same events. As expected.
///   D. Nearest: shape to 0.90 0.08320464062319999 (synthetic/svt_jitter,
///      sample 59509), to 0.60 0.15410867083107016 (tracker/vt_new_shape,
///      40183); size to 0.5 0.12185610665756108 (synthetic/vf, 42803), to
///      2.0 0.4945490584737362 (tracker/svt_with_run, 39183): the golden's
///      beats, within 1.1e-16 of its margins; the given runs' the same.
///      None within 1e-9. As expected.
///   F. 4,232 pushes of 625 samples: median 0.385 ms, largest 1.987 ms;
///      tracker/svt_calm_svt whole (233,499 samples, push and finish) 147.7
///      ms, its pushes median 0.386 ms, largest 0.961 ms.
void main() {
  final env = Platform.environment;
  File at(String key, String name) =>
      File(env[key] ?? '../../../munji-ai/exports/$name');
  final fnFile = at('MUNJI_FN_GOLDEN', 'fast_narrow_golden.json');
  final reFile = at('MUNJI_RE_GOLDEN', 'rate_engine_golden.json');

  test('sha256: this file\'s own, on known values', () {
    expect(
      _sha256(Uint8List(0)),
      'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
    );
    expect(
      _sha256(Uint8List.fromList(utf8.encode('abc'))),
      'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
    );
    expect(
      _sha256(
        Uint8List.fromList([
          for (var r = 0; r < 3; r++)
            for (var i = 0; i < 256; i++) i,
        ]),
      ),
      'f3a25aa93aa2fbba28d79260535bbd6a5eb0fc1c24a8b0f04e12b484c1dfe363',
    );
  });

  test('match and unlike on their own; the switches that are off', () {
    final len = bm.sizes(250).len, lag = bm.sizes(250).lag;
    final w = Float64List.fromList([
      for (var i = 0; i < len; i++) math.sin(i / 5),
    ]);
    final tpl = bm.Template(waveform: w, fs: 250, start: 0.0, end: 10.0);
    // a beat: the template, twice as big, 3 samples late in its window
    final beat = Float64List(len + 2 * lag);
    for (var i = 0; i < len; i++) {
      beat[lag + 3 + i] = 2 * w[i];
    }
    final m = bm.match([beat], tpl, 250);
    expect(m.shape[0], closeTo(1.0, 1e-12));
    expect(m.size[0], closeTo(2.0, 1e-12));
    final none = bm.match([beat, beat], null, 250);
    expect(none.shape.every((v) => v.isNaN), isTrue);
    expect(none.size.every((v) => v.isNaN), isTrue);
    expect(none.shape.length, 2);
    expect(() => bm.match([beat], tpl, 125), throwsArgumentError);
    expect(bm.unlike(double.nan, double.nan), isFalse);
    expect(bm.unlike(0.59, 1.0), isTrue);
    expect(bm.unlike(0.60, 1.0), isFalse);
    expect(bm.unlike(0.95, 0.49), isTrue);
    expect(bm.unlike(0.95, 0.5), isFalse);
    expect(bm.unlike(0.95, 2.0), isFalse);
    expect(bm.unlike(0.95, 2.01), isTrue);
    expect(() => FastNarrowTracker(update: true), throwsUnsupportedError);
    expect(
      () => FastNarrowTracker(updaterState: const {}),
      throwsUnsupportedError,
    );
    expect(
      () => FastNarrowTracker(
        template: bm.Template(waveform: w, fs: 125, start: 0, end: 10),
      ),
      throwsArgumentError,
    );
  });

  final missing = [
    for (final f in [fnFile, reFile])
      if (!f.existsSync()) f.path,
  ];
  if (missing.isNotEmpty) {
    test(
      'the tracker against the golden file',
      () {},
      skip:
          'no golden file at ${missing.join(', ')} (set MUNJI_FN_GOLDEN, '
          'MUNJI_RE_GOLDEN)',
    );
    return;
  }

  final golden = jsonDecode(fnFile.readAsStringSync()) as Map<String, dynamic>;
  final re = jsonDecode(reFile.readAsStringSync()) as Map<String, dynamic>;
  final reSignal = {
    for (final c in (re['cases'] as List).cast<Map<String, dynamic>>())
      c['name'] as String: c['signal_b64'] as String,
  };
  final cases = (golden['cases'] as List).cast<Map<String, dynamic>>();
  final tick = golden['push_samples'] as int;
  final fs = golden['fs'] as int;

  Float64List signalOf(Map<String, dynamic> c) {
    final s = c['signal'] as Map<String, dynamic>;
    if (s.containsKey('int16_uv_b64')) {
      final bytes = base64Decode(s['int16_uv_b64'] as String);
      final data = ByteData.sublistView(bytes);
      return Float64List.fromList([
        for (var i = 0; i < bytes.length ~/ 2; i++)
          data.getInt16(2 * i, Endian.little) / 1000.0,
      ]);
    }
    final bytes = base64Decode(reSignal[s['case'] as String]!);
    final sha = _sha256(bytes);
    if (sha != s['sha256']) {
      throw StateError(
        '${c['name']}: sha256 $sha, the golden\'s ${s['sha256']}',
      );
    }
    final data = ByteData.sublistView(bytes);
    return Float64List.fromList([
      for (var i = 0; i < bytes.length ~/ 8; i++)
        data.getFloat64(8 * i, Endian.little),
    ]);
  }

  bm.Template? templateOf(List<dynamic> events) {
    for (final e in events.cast<List<dynamic>>()) {
      if (e[0] == 'template') {
        final i = e[2] as Map<String, dynamic>;
        return bm.Template(
          waveform: Float64List.fromList([
            for (final v in i['waveform'] as List) (v as num).toDouble(),
          ]),
          fs: fs,
          start: (i['start'] as num).toDouble(),
          end: (i['end'] as num).toDouble(),
        );
      }
    }
    return null;
  }

  _Run run(
    Float64List x,
    double step, {
    bm.Template? template,
    bool trace = true,
    List<int> chunks = const [],
  }) {
    final steps = trace ? <Map<String, Object?>>[] : null;
    final sizes = chunks.isEmpty ? [tick] : chunks;
    final watch = Stopwatch()..start();
    final tr = FastNarrowTracker(
      fs: fs,
      step: step,
      template: template,
      trace: steps,
    );
    final events = <FastNarrowEvent>[];
    final pushUs = <int>[];
    var i = 0, k = 0;
    final one = Stopwatch();
    while (i < x.length) {
      final n = sizes[k % sizes.length];
      final part = Float64List.sublistView(x, i, math.min(i + n, x.length));
      one
        ..reset()
        ..start();
      events.addAll(tr.push(part));
      one.stop();
      if (part.length == tick) pushUs.add(one.elapsedMicroseconds);
      i += n;
      k++;
    }
    events.addAll(tr.finish());
    watch.stop();
    return _Run(events, steps, pushUs, watch.elapsedMicroseconds);
  }

  final signals = <String, Float64List>{};
  Float64List signal(Map<String, dynamic> c) =>
      signals.putIfAbsent(c['name'] as String, () => signalOf(c));

  final learnt = <String, _Run>{};
  final given = <String, _Run>{};
  final diff = _Diff();

  for (final c in cases) {
    final name = c['name'] as String;
    final step = (c['step'] as num).toDouble();
    test('A. $name: learnt and given', () {
      final x = signal(c);
      expect(x.length, c['samples'], reason: '$name: samples');
      final l = run(x, step);
      learnt[name] = l;
      final gl = c['learnt'] as Map<String, dynamic>;
      final bad = <String>[
        ..._compareEvents(l.events, gl['events'] as List, diff),
        ..._compareTrace(l.trace!, gl['trace'] as List, diff),
      ];
      final gg = c['given'] as Map<String, dynamic>?;
      final tpl = templateOf(gl['events'] as List);
      if ((gg == null) != (tpl == null)) {
        bad.add(
          'a given run in the golden: ${gg != null}, a template: '
          '${tpl != null}',
        );
      }
      if (gg != null && tpl != null) {
        final g = run(x, step, template: tpl);
        given[name] = g;
        bad
          ..addAll(
            _compareEvents(
              g.events,
              gg['events'] as List,
              diff,
            ).map((s) => 'given: $s'),
          )
          ..addAll(
            _compareTrace(
              g.trace!,
              gg['trace'] as List,
              diff,
            ).map((s) => 'given: $s'),
          );
        final mine = [
          for (final e in l.events)
            if (e.kind != 'template') e,
        ];
        if (!_same(
          [for (final e in g.events) _row(e)],
          [for (final e in mine) _row(e)],
        )) {
          bad.add(
            'given: its events are not the learnt run\'s without the '
            'template event',
          );
        }
      }
      if (bad.isNotEmpty) {
        // ignore: avoid_print
        print('  A. $name: ${bad.take(5).join('; ')}');
      }
      expect(bad, isEmpty, reason: name);
    });
  }

  test('A. the totals and the template', () {
    expect(learnt.length, cases.length, reason: 'every case ran');
    int count(Iterable<_Run> runs, bool Function(Map<String, Object?>) f) =>
        runs.fold(0, (s, r) => s + r.trace!.where(f).length);
    final decisions = count(learnt.values, (s) => s['stage'] == 'decide');
    final fast = count(
      learnt.values,
      (s) => s['stage'] == 'decide' && s['fast'] == true,
    );
    final matched = learnt.values.fold<int>(
      0,
      (s, r) =>
          s +
          r.trace!
              .where((e) => e['stage'] == 'match')
              .fold<int>(0, (a, e) => a + (e['beats'] as List).length),
    );
    final kinds = <String, int>{};
    for (final r in learnt.values) {
      for (final e in r.events) {
        kinds[e.kind] = (kinds[e.kind] ?? 0) + 1;
      }
    }
    final gDecisions = count(given.values, (s) => s['stage'] == 'decide');
    final gFast = count(
      given.values,
      (s) => s['stage'] == 'decide' && s['fast'] == true,
    );
    final windows = <String>{};
    final none = <String>[];
    learnt.forEach((name, r) {
      final t = [
        for (final e in r.events)
          if (e.kind == 'template') e.info['template'] as bm.Template,
      ];
      if (t.isEmpty) {
        none.add(name);
      } else {
        windows.add('${t.length} x [${t[0].start}, ${t[0].end}]');
      }
    });
    // ignore: avoid_print
    print(
      'A. learnt runs ${learnt.length}: $decisions decisions, $fast fast, '
      '$matched beats matched; events $kinds. Given runs ${given.length}: '
      '$gDecisions decisions, $gFast fast. Template ${learnt.length - none.length}'
      ' at $windows; none in $none. Largest difference: match shape '
      '${diff.shape}, size ${diff.size}, template waveform ${diff.waveform}',
    );
    expect(decisions, 3715);
    expect(fast, 486);
    expect(matched, 5027);
    expect(kinds, {'template': 29, 'alert': 8, 'report': 13});
    expect(given.length, 29);
    expect(gDecisions, 3505);
    expect(gFast, 486);
    expect(windows, {'1 x [0.0, 10.0]'});
    expect(none..sort(), ['cinc/a103l', 'cinc/a142s']);
  });

  test('B. tracker/svt pushed 250, 37 and 2,500 samples in turn', () {
    final c = cases.firstWhere((c) => c['name'] == 'tracker/svt');
    final r = run(
      signal(c),
      (c['step'] as num).toDouble(),
      chunks: const [250, 37, 2500],
    );
    final gl = c['learnt'] as Map<String, dynamic>;
    final bad = [
      ..._compareEvents(r.events, gl['events'] as List, _Diff()),
      ..._compareTrace(r.trace!, gl['trace'] as List, _Diff()),
    ];
    // ignore: avoid_print
    print('B. ${bad.isEmpty ? 'the golden\'s events and trace' : bad.take(5)}');
    expect(bad, isEmpty);
  });

  final traceOff = <String, _Run>{};
  for (final c in cases) {
    final name = c['name'] as String;
    test('C. $name: trace off', () {
      final r = run(signal(c), (c['step'] as num).toDouble(), trace: false);
      traceOff[name] = r;
      final bad = _compareEvents(
        r.events,
        (c['learnt'] as Map<String, dynamic>)['events'] as List,
        _Diff(),
      );
      expect(bad, isEmpty, reason: name);
    });
  }

  test('C. the count', () {
    // ignore: avoid_print
    print(
      'C. trace off: ${traceOff.length} of ${cases.length} the same events',
    );
    expect(traceOff.length, cases.length);
  });

  test('D. margins', () {
    final lines = {
      'shape_near_alike': ('shape', 0.90),
      'shape_near_unlike': ('shape', 0.60),
      'size_near_half': ('size', 0.5),
      'size_near_twice': ('size', 2.0),
    };
    Map<String, (double, String, int)> nearest(Map<String, _Run> runs) {
      final best = {for (final k in lines.keys) k: (double.infinity, '', -1)};
      runs.forEach((name, r) {
        for (final s in r.trace!) {
          if (s['stage'] != 'match') continue;
          for (final b in (s['beats'] as List).cast<List<Object>>()) {
            lines.forEach((k, l) {
              final v = (l.$1 == 'shape' ? b[1] : b[2]) as double;
              final d = (v - l.$2).abs();
              if (!v.isNaN && d < best[k]!.$1) best[k] = (d, name, b[0] as int);
            });
          }
        }
      });
      return best;
    }

    final m = golden['margins'] as Map<String, dynamic>;
    final mine = nearest(learnt);
    final ofGiven = nearest(given);
    for (final k in lines.keys) {
      final g = m[k] as Map<String, dynamic>;
      // ignore: avoid_print
      print(
        'D. $k: ${mine[k]!.$1} (${mine[k]!.$2}, sample ${mine[k]!.$3}); the '
        'golden\'s ${g['margin']} (${g['case']}, sample ${g['sample']}); '
        'given runs ${ofGiven[k]!.$1}',
      );
      expect(mine[k]!.$1, greaterThan(1e-9), reason: k);
      expect(ofGiven[k]!.$1, greaterThan(1e-9), reason: 'given: $k');
    }
  });

  test('F. speed (debug test run, trace off)', () {
    final all = [for (final r in traceOff.values) ...r.pushUs]..sort();
    final longest = traceOff['tracker/svt_calm_svt'];
    if (all.isEmpty || longest == null) {
      fail('C did not run');
    }
    final median = all.length.isOdd
        ? all[all.length ~/ 2].toDouble()
        : (all[all.length ~/ 2 - 1] + all[all.length ~/ 2]) / 2;
    // ignore: avoid_print
    print(
      'F. one push of $tick samples, ${all.length} pushes: median '
      '${(median / 1000).toStringAsFixed(3)} ms, largest '
      '${(all.last / 1000).toStringAsFixed(3)} ms; tracker/svt_calm_svt '
      '(${signals['tracker/svt_calm_svt']!.length} samples) whole: '
      '${(longest.totalUs / 1000).toStringAsFixed(1)} ms, its pushes median '
      '${(_median(longest.pushUs) / 1000).toStringAsFixed(3)} ms, largest '
      '${(longest.pushUs.reduce(math.max) / 1000).toStringAsFixed(3)} ms',
    );
  });
}

class _Run {
  _Run(this.events, this.trace, this.pushUs, this.totalUs);
  final List<FastNarrowEvent> events;
  final List<Map<String, Object?>>? trace;
  final List<int> pushUs; // each push of push_samples, microseconds
  final int totalUs; // the whole run with finish()
}

/// The largest difference of what is compared within 1e-12.
class _Diff {
  double shape = 0, size = 0, waveform = 0;
}

const double _tol = 1e-12;

double _median(List<int> a) {
  final s = [...a]..sort();
  final n = s.length;
  return n.isOdd ? s[n ~/ 2].toDouble() : (s[n ~/ 2 - 1] + s[n ~/ 2]) / 2;
}

/// An event as the golden keeps it: [kind, t, info]; a template event's info
/// {start, end, waveform}.
List<Object?> _row(FastNarrowEvent e) {
  if (e.kind == 'template') {
    final t = e.info['template'] as bm.Template;
    return [
      e.kind,
      e.t,
      {'start': t.start, 'end': t.end, 'waveform': t.waveform.toList()},
    ];
  }
  return [e.kind, e.t, e.info];
}

/// Exactly the golden's: the same types (an int an int, a double a double),
/// null as NaN, the same keys. (Two of this file's own: NaN as NaN.)
bool _same(Object? a, Object? g) {
  if (g == null) return a == null || (a is double && a.isNaN);
  if (g is bool) return a is bool && a == g;
  if (g is int) return a is int && a == g;
  if (g is double) return a is double && (a == g || (a.isNaN && g.isNaN));
  if (g is String) return a == g;
  if (g is List) {
    if (a is! List || a.length != g.length) return false;
    for (var i = 0; i < g.length; i++) {
      if (!_same(a[i], g[i])) return false;
    }
    return true;
  }
  if (g is Map) {
    if (a is! Map || a.length != g.length) return false;
    for (final k in g.keys) {
      if (!a.containsKey(k) || !_same(a[k], g[k])) return false;
    }
    return true;
  }
  return false;
}

/// Within [_tol] of the golden's (null as NaN); the difference is kept.
bool _near(double a, Object? g, void Function(double) keep) {
  if (g == null) return a.isNaN;
  final d = (a - (g as num).toDouble()).abs();
  if (d.isNaN) return false;
  keep(d);
  return d <= _tol;
}

List<String> _compareEvents(
  List<FastNarrowEvent> mine,
  List<dynamic> gold,
  _Diff diff,
) {
  final bad = <String>[];
  if (mine.length != gold.length) {
    bad.add(
      '${mine.length} events, the golden ${gold.length}: '
      '${[for (final e in mine) '${e.kind} ${e.t}']} against '
      '${[for (final g in gold) '${g[0]} ${g[1]}']}',
    );
    return bad;
  }
  for (var i = 0; i < mine.length; i++) {
    final a = _row(mine[i]);
    final g = gold[i] as List;
    if (a[0] != g[0] || !_same(a[1], g[1])) {
      bad.add('event $i ${a[0]} ${a[1]}, the golden ${g[0]} ${g[1]}');
      continue;
    }
    final ai = a[2] as Map, gi = g[2] as Map;
    if (a[0] == 'template') {
      final aw = ai['waveform'] as List<double>, gw = gi['waveform'] as List;
      var ok =
          _same(ai['start'], gi['start']) &&
          _same(ai['end'], gi['end']) &&
          aw.length == gw.length;
      for (var k = 0; ok && k < aw.length; k++) {
        ok = _near(
          aw[k],
          gw[k],
          (d) => diff.waveform = math.max(diff.waveform, d),
        );
      }
      if (!ok) bad.add('event $i: the template differs');
    } else if (!_same(ai, gi)) {
      bad.add('event $i ${a[0]} ${a[1]}: info $ai, the golden $gi');
    }
  }
  return bad;
}

List<String> _compareTrace(
  List<Map<String, Object?>> mine,
  List<dynamic> gold,
  _Diff diff,
) {
  final bad = <String>[];
  final n = math.min(mine.length, gold.length);
  for (var i = 0; i < n && bad.length < 5; i++) {
    final a = mine[i];
    final g = gold[i] as Map<String, dynamic>;
    if (a['stage'] != g['stage']) {
      bad.add('trace $i: ${a['stage']}, the golden ${g['stage']}');
      continue;
    }
    if (g['stage'] != 'match') {
      if (!_same(a, g)) bad.add('trace $i: $a, the golden $g');
      continue;
    }
    final ab = a['beats'] as List, gb = g['beats'] as List;
    var ok = a.length == g.length && ab.length == gb.length;
    for (var k = 0; ok && k < ab.length; k++) {
      final x = ab[k] as List, y = gb[k] as List;
      ok =
          _same(x[0], y[0]) &&
          _near(
            x[1] as double,
            y[1],
            (d) => diff.shape = math.max(diff.shape, d),
          ) &&
          _near(
            x[2] as double,
            y[2],
            (d) => diff.size = math.max(diff.size, d),
          );
    }
    if (!ok) bad.add('trace $i: match ${a['beats']}, the golden ${g['beats']}');
  }
  if (mine.length != gold.length) {
    bad.add('${mine.length} trace entries, the golden ${gold.length}');
  }
  return bad;
}

/// SHA-256 (FIPS 180-4), for the app cases' signals: the crypto package is
/// not one of this app's dependencies.
String _sha256(Uint8List data) {
  const k = [
    0x428a2f98,
    0x71374491,
    0xb5c0fbcf,
    0xe9b5dba5,
    0x3956c25b,
    0x59f111f1,
    0x923f82a4,
    0xab1c5ed5,
    0xd807aa98,
    0x12835b01,
    0x243185be,
    0x550c7dc3,
    0x72be5d74,
    0x80deb1fe,
    0x9bdc06a7,
    0xc19bf174,
    0xe49b69c1,
    0xefbe4786,
    0x0fc19dc6,
    0x240ca1cc,
    0x2de92c6f,
    0x4a7484aa,
    0x5cb0a9dc,
    0x76f988da,
    0x983e5152,
    0xa831c66d,
    0xb00327c8,
    0xbf597fc7,
    0xc6e00bf3,
    0xd5a79147,
    0x06ca6351,
    0x14292967,
    0x27b70a85,
    0x2e1b2138,
    0x4d2c6dfc,
    0x53380d13,
    0x650a7354,
    0x766a0abb,
    0x81c2c92e,
    0x92722c85,
    0xa2bfe8a1,
    0xa81a664b,
    0xc24b8b70,
    0xc76c51a3,
    0xd192e819,
    0xd6990624,
    0xf40e3585,
    0x106aa070,
    0x19a4c116,
    0x1e376c08,
    0x2748774c,
    0x34b0bcb5,
    0x391c0cb3,
    0x4ed8aa4a,
    0x5b9cca4f,
    0x682e6ff3,
    0x748f82ee,
    0x78a5636f,
    0x84c87814,
    0x8cc70208,
    0x90befffa,
    0xa4506ceb,
    0xbef9a3f7,
    0xc67178f2,
  ];
  final h = [
    0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, //
    0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
  ];
  const mask = 0xffffffff;
  int rotr(int x, int n) => ((x >> n) | (x << (32 - n))) & mask;
  final len = ((data.length + 9 + 63) ~/ 64) * 64;
  final m = Uint8List(len)..setRange(0, data.length, data);
  m[data.length] = 0x80;
  final bd = ByteData.sublistView(m);
  final bits = data.length * 8;
  bd.setUint32(len - 8, bits ~/ 0x100000000);
  bd.setUint32(len - 4, bits & mask);
  final w = Uint32List(64);
  for (var off = 0; off < len; off += 64) {
    for (var t = 0; t < 16; t++) {
      w[t] = bd.getUint32(off + 4 * t);
    }
    for (var t = 16; t < 64; t++) {
      final s0 = rotr(w[t - 15], 7) ^ rotr(w[t - 15], 18) ^ (w[t - 15] >> 3);
      final s1 = rotr(w[t - 2], 17) ^ rotr(w[t - 2], 19) ^ (w[t - 2] >> 10);
      w[t] = (w[t - 16] + s0 + w[t - 7] + s1) & mask;
    }
    var a = h[0], b = h[1], c = h[2], d = h[3];
    var e = h[4], f = h[5], g = h[6], hh = h[7];
    for (var t = 0; t < 64; t++) {
      final s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25);
      final ch = (e & f) ^ ((~e & mask) & g);
      final t1 = (hh + s1 + ch + k[t] + w[t]) & mask;
      final s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22);
      final maj = (a & b) ^ (a & c) ^ (b & c);
      final t2 = (s0 + maj) & mask;
      hh = g;
      g = f;
      f = e;
      e = (d + t1) & mask;
      d = c;
      c = b;
      b = a;
      a = (t1 + t2) & mask;
    }
    h[0] = (h[0] + a) & mask;
    h[1] = (h[1] + b) & mask;
    h[2] = (h[2] + c) & mask;
    h[3] = (h[3] + d) & mask;
    h[4] = (h[4] + e) & mask;
    h[5] = (h[5] + f) & mask;
    h[6] = (h[6] + g) & mask;
    h[7] = (h[7] + hh) & mask;
  }
  return [for (final v in h) v.toRadixString(16).padLeft(8, '0')].join();
}
