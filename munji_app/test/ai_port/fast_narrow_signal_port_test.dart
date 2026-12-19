import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/ai/ai_signal.dart';
import 'package:munji_app/ai/beat_match.dart' as bm show calSec;
import 'package:munji_app/ai/packet_stream.dart' show GapCause;

import 'golden_v2_feed.dart';

/// The SVT tracker on AiSignal's timeline (lib/ai/ai_signal.dart, 7-7b)
/// against munji-ai's reference (munji_ai/inference/app_reference.py:
/// __init__, stop, _resume, finish, _tick and _fast_narrow_events; munji_ai
/// 068b3a6 with 7-7b.0, a wear that ends in a gap gives the tracker nothing
/// more), on the cases of its golden file version 2, read where it is, never
/// copied here:
///
///   flutter test test/ai_port/fast_narrow_signal_port_test.dart
///
/// MUNJI_GOLDEN_V2  exports/app_reference_golden_v2.json (default: munji-ai
///                  beside this repository's folder)
///
/// Each case fed as golden_v2_feed.dart feeds it (goldenEventList,
/// feedEvents, then finish()), with standInModels (the tracker reads only
/// the filtered signal, so the models do not change what it does) and
/// traceFastNarrow. Times are seconds on the timeline: a tracker's start
/// plus its trace's t. A tracker's events: its template event, at the end
/// of the 10 s stretch its trace's learn entry made the template from; its
/// alert and report events, the fastNarrowRows from its start to the next
/// tracker's.
///
/// A. Every tracker of every case, in order: its start, given or learnt,
///    its decisions, fast decisions and matched beats (the trace's decide,
///    decide with fast, the beats of match), its first and last decision,
///    its events (kind, t); and the totals.
/// B. Each case's fastNarrowRows (t, kind, usable, lead_off) the golden's
///    fast_narrow: t within its time_s (1e-6), the rest exactly.
///    (tracker_template is checked in patch_on_port_test.dart.)
/// C. synthetic/svt with one packet event left out: the packet at index
///    3125, then the one at index 4375 (counted from 0 among the packet
///    events, in goldenEventList's order): the gap, the trackers, the rows,
///    tracker_template.
/// D. A wear that ends in a gap: gap/link_down and gap/charging with only
///    their events before 130.0 s, gap/lead_off with only its events before
///    120.0 s, then finish(): the timeline stopped at the finish, the
///    trackers, no row.
///
/// Expected (19 December 2026, written before the first run; the task
/// file's, 7-7b, worked out in munji-ai 068b3a6 with 7-7b.0: AppReference
/// through run_events on the same events, stand-in models, each tracker
/// given a trace; that run gives the golden's tracker_template in 26 of 26
/// cases, and its fast_narrow stage in 26 of 26):
///   A. Per tracker: start s, template, decisions, fast, matched, first,
///      last, events (template 10: a template event at 10 s):
///        synthetic/clean        0 learnt 105  0   0  40 300   template 10
///        synthetic/vf           0 learnt 105 17 187  40 300   template 10
///        synthetic/af           0 learnt 209  0   0  40 560   template 10
///        synthetic/asystole     0 learnt  65  0   0  40 200   template 10
///        synthetic/brady        0 learnt 113  0   0  40 320   template 10
///        synthetic/profound     0 learnt 113  0   0  40 320   template 10
///        synthetic/svt          0 learnt 116 24 266  40 327.5 template 10,
///                                                     alert 170, report 170
///        synthetic/svt_jitter   0 learnt 116 28 258  40 327.5 template 10,
///                                                     report 177.5
///        synthetic/pvc          0 learnt 129  0   0  40 360   template 10
///        synthetic/noise        0 learnt  89  0   0  40 260   template 10
///        synthetic/lead_off     0 learnt  33  0   0  40 120   template 10
///                             150 learnt  21  0   0 190 240   template 160
///        synthetic/wct          0 learnt  89  0   0  40 260   template 10
///        synthetic/small        0 learnt  33  0   0  40 120   template 10
///        gap/packet_lost        0 learnt  25  0   0  40 100   template 10
///                             102.5 given 64  0   0 142.5 300 none
///        gap/link_down          0 learnt  25  0   0  40 100   template 10
///                             160 given   41  0   0 200 300   none
///        gap/lead_off           0 learnt  25  0   0  40 100   template 10
///                             135 learnt  51  0   0 175 300   template 145
///        gap/lead_off_while_down 0 learnt 25  0   0  40 100   template 10
///                             160 learnt  41  0   0 200 300   template 170
///        gap/restart            0 learnt  25  0   0  40 100   template 10
///                             145 learnt  47  0   0 185 300   template 155
///        gap/charging           0 learnt  25  0   0  40 100   template 10
///                             160 learnt  41  0   0 200 300   template 170
///        cinc/a142s             0 learnt 105  0   0  40 300   none
///        cinc/b124s             0 learnt 105  0   0  40 300   template 10
///        cinc/a103l             0 learnt 105  0   0  40 300   none
///        fantasia/f1o02         0 learnt 105  0   0  40 300   template 10
///        cinc/t106s             0 learnt 105  0   0  40 300   none
///        cinc/v131l             0 learnt 105  0   0  40 300   template 10
///        cinc/f450s             0 learnt 105  0   0  40 300   template 20
///      In all: 33 trackers, 2 given the template; 2,506 decisions, 69
///      fast, 711 beats matched; events 28 template, 1 alert, 2 report.
///   B. synthetic/svt (170.0 alert true false) and (170.0 report true
///      false); synthetic/svt_jitter (177.5 report true false); none
///      elsewhere.
///   C. Index 3125 (t 100.032): the gap [100.0, 100.032] s, bluetooth; the
///      trackers (0, learnt, 25, 0, 0, 40, 100, template 10) and (102.5,
///      given, 75, 24, 266, 142.5, 327.5, alert 170 and report 170); the
///      rows (170.0 alert true false) and (170.0 report true false);
///      tracker_template [0.0, 10.0, 10.0].
///      Index 4375 (t 140.032): the gap [140.0, 140.032] s; the trackers
///      (0, learnt, 41, 0, 0, 40, 140, template 10) and (142.5, given, 59,
///      21, 247, 182.5, 327.5, report 182.5); one row (182.5 report false
///      false): usable false, as the rate window reads the gate block
///      holding the gap. No alert: the new tracker cannot see the run's
///      onset (the reference's behaviour at 068b3a6, pinned as it is).
///   D. Each: the timeline stopped at the finish; one tracker (0, learnt,
///      25, 0, 0, 40, 100, template 10), no row. (Before 7-7b.0 the
///      reference gave 35 decisions, the last at 125, and 31, the last at
///      115: what pushing the missing samples after the finish gives.)
///
/// Result (19 December 2026, munji-app 5432b8f plus this change, munji_ai
/// 4da96f1 (7-7b.0 in), a macOS computer; the first run):
///   A. Every tracker of the 26 cases as the table, start, template,
///      decisions, fast, matched, first, last and events. In all: 33
///      trackers, 2 given; 2,506 decisions, 69 fast, 711 beats matched;
///      events 28 template, 1 alert, 2 report. As expected.
///   B. synthetic/svt (170.0 alert true false) and (170.0 report true
///      false), synthetic/svt_jitter (177.5 report true false), none
///      elsewhere: the golden's. As expected.
///   C. Index 3125 (t 100.032): the gap [100.0, 100.032] s, bluetooth; the
///      trackers, the rows and tracker_template [0.0, 10.0, 10.0] as
///      expected. Index 4375 (t 140.032): the gap [140.0, 140.032] s,
///      bluetooth; the trackers and the one row (182.5 report false false)
///      as expected; tracker_template [0.0, 10.0, 10.0]. One measurement
///      in both.
///   D. gap/link_down, gap/charging (before 130.0 s) and gap/lead_off
///      (before 120.0 s): the timeline stopped at the finish, one tracker
///      (0, learnt, 25, 0, 0, 40, 100, template 10), no row. As expected.
void main() {
  final env = Platform.environment;
  final goldenFile = File(
    env['MUNJI_GOLDEN_V2'] ??
        '../../../munji-ai/exports/app_reference_golden_v2.json',
  );
  if (!goldenFile.existsSync()) {
    test(
      'the SVT tracker in AiSignal',
      () {},
      skip: 'no golden file at ${goldenFile.path} (set MUNJI_GOLDEN_V2)',
    );
    return;
  }
  final golden =
      jsonDecode(goldenFile.readAsStringSync()) as Map<String, dynamic>;
  final timeTol = ((golden['tolerances'] as Map)['time_s'] as num).toDouble();
  final cases = (golden['cases'] as List).cast<Map<String, dynamic>>();

  List<GoldenEvent> eventsOf(Map<String, dynamic> c) {
    final input = c['input'] as Map<String, dynamic>;
    return goldenEventList(
      base64.decode(input['packets_b64'] as String),
      input['arrivals'] as List,
      input['events'] as List,
    );
  }

  AiSignal run(List<GoldenEvent> events, {bool Function(AiSignal)? before}) {
    final sig = AiSignal(standInModels, traceFastNarrow: true);
    final refused = feedEvents(sig, events);
    expect(refused, 0, reason: 'notifications refused');
    if (before != null) expect(before(sig), isTrue, reason: 'before finish');
    sig.finish();
    return sig;
  }

  final got = <String, List<_Tracker>>{};
  final totals = _Totals();

  for (final c in cases) {
    final name = c['name'] as String;
    test('A and B. $name', () {
      final sig = run(eventsOf(c));
      final trackers = _trackersOf(sig);
      got[name] = trackers;
      totals.add(trackers);
      final want = _expected[name];
      expect(want, isNotNull, reason: 'a case not in the task file');
      // ignore: avoid_print
      print('  A. $name: ${trackers.map(_shown).join('; ')}');
      expect(
        trackers.map(_shown).toList(),
        want!.map(_shown).toList(),
        reason: 'A: $name',
      );
      final rows = [
        for (final r in sig.fastNarrowRows) (r.t, r.kind, r.usable, r.leadOff),
      ];
      final wantRows = [
        for (final r
            in ((c['expected'] as Map)['fast_narrow'] as List).cast<Map>())
          (
            (r['t'] as num).toDouble(),
            r['kind'] as String,
            r['usable'] as bool,
            r['lead_off'] as bool?,
          ),
      ];
      expect(rows.length, wantRows.length, reason: 'B: $name rows $rows');
      for (var k = 0; k < rows.length; k++) {
        expect(
          (rows[k].$1 - wantRows[k].$1).abs() <= timeTol &&
              rows[k].$2 == wantRows[k].$2 &&
              rows[k].$3 == wantRows[k].$3 &&
              rows[k].$4 == wantRows[k].$4,
          isTrue,
          reason: 'B: $name row $k ${rows[k]}, the golden ${wantRows[k]}',
        );
      }
      expect(
        rows.map((r) => '${r.$1} ${r.$2} ${r.$3} ${r.$4}').toList(),
        _expectedRows[name] ?? const <String>[],
        reason: 'B: $name, the task file',
      );
    });
  }

  test('A. the totals', () {
    // ignore: avoid_print
    print(
      'A. ${got.length} cases: ${totals.trackers} trackers, ${totals.given} '
      'given the template; ${totals.decisions} decisions, ${totals.fast} '
      'fast, ${totals.matched} beats matched; events ${totals.events}',
    );
    expect(got.length, 26);
    expect(
      [
        totals.trackers,
        totals.given,
        totals.decisions,
        totals.fast,
        totals.matched,
      ],
      [33, 2, 2506, 69, 711],
    );
    expect(totals.events, {'template': 28, 'alert': 1, 'report': 2});
  });

  final svt = cases.firstWhere((c) => c['name'] == 'synthetic/svt');
  for (final (index, at, trackers, rows, gap, cause, tracker) in [
    (
      3125,
      100.032,
      const [
        _Tracker(0, false, 25, 0, 0, 40, 100, [('template', 10)]),
        _Tracker(102.5, true, 75, 24, 266, 142.5, 327.5, [
          ('alert', 170),
          ('report', 170),
        ]),
      ],
      const ['170.0 alert true false', '170.0 report true false'],
      (100.0, 100.032),
      GapCause.bluetooth as GapCause?,
      [0.0, 10.0, 10.0] as List<double>?,
    ),
    (
      4375,
      140.032,
      const [
        _Tracker(0, false, 41, 0, 0, 40, 140, [('template', 10)]),
        _Tracker(142.5, true, 59, 21, 247, 182.5, 327.5, [('report', 182.5)]),
      ],
      const ['182.5 report false false'],
      (140.0, 140.032),
      null, // not given by the task file: written out
      null, // not given by the task file: written out
    ),
  ]) {
    test('C. synthetic/svt without the packet at index $index', () {
      final events = eventsOf(svt);
      final packets = [
        for (var i = 0; i < events.length; i++)
          if (events[i].kind == 'packet') i,
      ];
      final left = events[packets[index]];
      expect(left.t, closeTo(at, 1e-9), reason: 'the packet left out');
      final sig = run([...events]..removeAt(packets[index]));
      final tl = sig.timeline;
      final gaps = [
        for (final g in tl.gaps)
          (g.first / AiSignal.fs, g.end / AiSignal.fs, g.cause),
      ];
      final shown = _trackersOf(sig).map(_shown).toList();
      final rowsGot = [
        for (final r in sig.fastNarrowRows)
          '${r.t} ${r.kind} ${r.usable} ${r.leadOff}',
      ];
      final templates = [
        for (final p in [...sig.patchOns, sig.patchOn])
          p.toJson()['tracker_template'],
      ];
      // ignore: avoid_print
      print(
        'C. index $index (t ${left.t}): gaps $gaps; measurements '
        '${tl.measurements}; trackers $shown; rows $rowsGot; '
        'tracker_template $templates',
      );
      expect(gaps.length, 1, reason: 'one gap');
      expect(gaps.single.$1, gap.$1);
      expect(gaps.single.$2, closeTo(gap.$2, 1e-9));
      if (cause != null) expect(gaps.single.$3, cause);
      expect(shown, trackers.map(_shown).toList());
      expect(rowsGot, rows);
      if (tracker != null) expect(templates, [tracker]);
    });
  }

  for (final (name, before) in [
    ('gap/link_down', 130.0),
    ('gap/charging', 130.0),
    ('gap/lead_off', 120.0),
  ]) {
    test('D. $name with only its events before $before s', () {
      final c = cases.firstWhere((c) => c['name'] == name);
      final events = [
        for (final e in eventsOf(c))
          if (e.t < before) e,
      ];
      var stopped = false;
      final sig = run(
        events,
        before: (s) {
          stopped = s.timeline.stopped;
          return true;
        },
      );
      final shown = _trackersOf(sig).map(_shown).toList();
      // ignore: avoid_print
      print(
        'D. $name before $before s: stopped at the finish $stopped; '
        'trackers $shown; rows ${sig.fastNarrowRows.length}',
      );
      expect(stopped, isTrue, reason: 'the timeline stopped at the finish');
      expect(shown, [
        _shown(const _Tracker(0, false, 25, 0, 0, 40, 100, [('template', 10)])),
      ]);
      expect(sig.fastNarrowRows, isEmpty);
    });
  }
}

/// One tracker as A sees it: its start (s), given the template, decisions,
/// fast decisions, matched beats, first and last decision (s), events.
class _Tracker {
  const _Tracker(
    this.start,
    this.given,
    this.decisions,
    this.fast,
    this.matched,
    this.first,
    this.last,
    this.events,
  );

  final double start;
  final bool given;
  final int decisions, fast, matched;
  final double first, last;
  final List<(String, double)> events;
}

/// A tracker written out, exact: its numbers as doubles print them.
String _shown(_Tracker t) =>
    '(${t.start.toDouble()}, ${t.given ? 'given' : 'learnt'}, '
    '${t.decisions}, ${t.fast}, ${t.matched}, ${t.first.toDouble()}, '
    '${t.last.toDouble()}, '
    '${t.events.isEmpty ? 'none' : t.events.map((e) => '${e.$1} ${e.$2.toDouble()}').join(' and ')})';

/// Each tracker of [sig], from fastNarrowRuns (their traces), its template
/// event from its learn entry, its rows from fastNarrowRows.
List<_Tracker> _trackersOf(AiSignal sig) {
  final runs = sig.fastNarrowRuns;
  return [
    for (var k = 0; k < runs.length; k++)
      () {
        final r = runs[k];
        final s = r.start / AiSignal.fs;
        final until = k + 1 < runs.length
            ? runs[k + 1].start / AiSignal.fs
            : double.infinity;
        final trace = r.trace!;
        final decide = [
          for (final e in trace)
            if (e['stage'] == 'decide') e,
        ];
        return _Tracker(
          s,
          r.given,
          decide.length,
          decide.where((e) => e['fast'] == true).length,
          trace
              .where((e) => e['stage'] == 'match')
              .fold<int>(0, (a, e) => a + (e['beats'] as List).length),
          decide.isEmpty ? double.nan : s + (decide.first['t'] as double),
          decide.isEmpty ? double.nan : s + (decide.last['t'] as double),
          [
            for (final e in trace)
              if (e['stage'] == 'learn' && e['template'] == true)
                ('template', s + ((e['stretch'] as int) + 1) * bm.calSec),
            for (final row in sig.fastNarrowRows)
              if (row.t >= s && row.t < until) (row.kind, row.t),
          ],
        );
      }(),
  ];
}

class _Totals {
  int trackers = 0, given = 0, decisions = 0, fast = 0, matched = 0;
  final Map<String, int> events = {};

  void add(List<_Tracker> ts) {
    for (final t in ts) {
      trackers++;
      if (t.given) given++;
      decisions += t.decisions;
      fast += t.fast;
      matched += t.matched;
      for (final e in t.events) {
        events[e.$1] = (events[e.$1] ?? 0) + 1;
      }
    }
  }
}

const _t10 = [('template', 10.0)];

/// A's table, the task file's (the doc comment's).
const Map<String, List<_Tracker>> _expected = {
  'synthetic/clean': [_Tracker(0, false, 105, 0, 0, 40, 300, _t10)],
  'synthetic/vf': [_Tracker(0, false, 105, 17, 187, 40, 300, _t10)],
  'synthetic/af': [_Tracker(0, false, 209, 0, 0, 40, 560, _t10)],
  'synthetic/asystole': [_Tracker(0, false, 65, 0, 0, 40, 200, _t10)],
  'synthetic/brady': [_Tracker(0, false, 113, 0, 0, 40, 320, _t10)],
  'synthetic/profound': [_Tracker(0, false, 113, 0, 0, 40, 320, _t10)],
  'synthetic/svt': [
    _Tracker(0, false, 116, 24, 266, 40, 327.5, [
      ('template', 10),
      ('alert', 170),
      ('report', 170),
    ]),
  ],
  'synthetic/svt_jitter': [
    _Tracker(0, false, 116, 28, 258, 40, 327.5, [
      ('template', 10),
      ('report', 177.5),
    ]),
  ],
  'synthetic/pvc': [_Tracker(0, false, 129, 0, 0, 40, 360, _t10)],
  'synthetic/noise': [_Tracker(0, false, 89, 0, 0, 40, 260, _t10)],
  'synthetic/lead_off': [
    _Tracker(0, false, 33, 0, 0, 40, 120, _t10),
    _Tracker(150, false, 21, 0, 0, 190, 240, [('template', 160)]),
  ],
  'synthetic/wct': [_Tracker(0, false, 89, 0, 0, 40, 260, _t10)],
  'synthetic/small': [_Tracker(0, false, 33, 0, 0, 40, 120, _t10)],
  'gap/packet_lost': [
    _Tracker(0, false, 25, 0, 0, 40, 100, _t10),
    _Tracker(102.5, true, 64, 0, 0, 142.5, 300, []),
  ],
  'gap/link_down': [
    _Tracker(0, false, 25, 0, 0, 40, 100, _t10),
    _Tracker(160, true, 41, 0, 0, 200, 300, []),
  ],
  'gap/lead_off': [
    _Tracker(0, false, 25, 0, 0, 40, 100, _t10),
    _Tracker(135, false, 51, 0, 0, 175, 300, [('template', 145)]),
  ],
  'gap/lead_off_while_down': [
    _Tracker(0, false, 25, 0, 0, 40, 100, _t10),
    _Tracker(160, false, 41, 0, 0, 200, 300, [('template', 170)]),
  ],
  'gap/restart': [
    _Tracker(0, false, 25, 0, 0, 40, 100, _t10),
    _Tracker(145, false, 47, 0, 0, 185, 300, [('template', 155)]),
  ],
  'gap/charging': [
    _Tracker(0, false, 25, 0, 0, 40, 100, _t10),
    _Tracker(160, false, 41, 0, 0, 200, 300, [('template', 170)]),
  ],
  'cinc/a142s': [_Tracker(0, false, 105, 0, 0, 40, 300, [])],
  'cinc/b124s': [_Tracker(0, false, 105, 0, 0, 40, 300, _t10)],
  'cinc/a103l': [_Tracker(0, false, 105, 0, 0, 40, 300, [])],
  'fantasia/f1o02': [_Tracker(0, false, 105, 0, 0, 40, 300, _t10)],
  'cinc/t106s': [_Tracker(0, false, 105, 0, 0, 40, 300, [])],
  'cinc/v131l': [_Tracker(0, false, 105, 0, 0, 40, 300, _t10)],
  'cinc/f450s': [
    _Tracker(0, false, 105, 0, 0, 40, 300, [('template', 20)]),
  ],
};

/// B's rows, the task file's: t, kind, usable, lead_off; none elsewhere.
const Map<String, List<String>> _expectedRows = {
  'synthetic/svt': ['170.0 alert true false', '170.0 report true false'],
  'synthetic/svt_jitter': ['177.5 report true false'],
};
