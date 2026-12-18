import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/ai/ai_signal.dart';
import 'package:munji_app/ai/beat_track.dart';
import 'package:munji_app/ai/qrs_detect.dart' as qd;
import 'package:munji_app/ai/rate_engine.dart' as re;
import 'package:munji_app/ai/rate_rules.dart';

import 'golden_v2_feed.dart';

/// BeatTrack's port (lib/ai/beat_track.dart: placeAndFloor and BeatTrack)
/// against munji-ai's on_beat_check calls in exports/decision_golden_v2.json
/// (munji_ai 0a368cb, 7-6b.0), on the cases of
/// exports/app_reference_golden_v2.json; both read where they are, never
/// copied here:
///
///   flutter test test/ai_port/beat_track_port_test.dart
///
/// MUNJI_GOLDEN_V2  the app golden, version 2 (default: munji-ai beside this
///                  repository's folder)
/// MUNJI_DL_GOLDEN  the decision layer's golden (default: the same folder)
///
/// For each case: its events fed to AiSignal with stand-in models
/// (golden_v2_feed.dart; the filter reads no model), finish(), and x =
/// AiSignal.filtered, NaN where samples are missing. Then for each beat row
/// of the case's expected.beat, in order: E = round(t x 250), start = E -
/// 5000, analysed = the row's usable, the centres the first item of each of
/// its beats when usable; addWindow(x[0:E], start, analysed, centres). Then
/// flush(x). Each update must be the case's on_beat_check call (args[0]), in
/// order: t, beats, spans and final, all exactly.
///
/// x is not Python's bit for bit (the filter stage agrees to about 1e-12): a
/// band-pass maximum that close to a tie could move an R by one sample. The
/// comparison is not widened for it.
///
/// Expected (18 December 2026, written before the first run; the task
/// file's, 7-6b):
///   A. Signal. 26 cases; x has one sample for every sample on the
///      timeline. NaN: 0 in 19 cases; synthetic/lead_off 7,496,
///      gap/packet_lost 8, gap/link_down 15,000, gap/lead_off 8,744,
///      gap/lead_off_while_down 15,000, gap/restart 11,248, gap/charging
///      15,000 (the Python reference's counts).
///   B. Updates. 778 of 778 the same: 752 windows and 26 flushes; 678
///      analysed spans and 9,053 beats in all. Per case 30 updates, except
///      synthetic/af 56, synthetic/asystole 20, synthetic/brady, profound,
///      svt and svt_jitter 32 each, synthetic/pvc 36, synthetic/noise 26,
///      synthetic/lead_off 24, synthetic/wct 26 and synthetic/small 12.
///   C. The 11 fixed in 7-6b.0 are among them, the same: synthetic/lead_off
///      at 130 and 170 s; each gap/ case at 110 s; gap/link_down,
///      gap/lead_off_while_down and gap/charging at 180 s as well, with 12
///      beats each.
///   D. Errors. 2 of 2 throw: a window 1 sample early, a centre 1 sample
///      past its window.
///   E. NaN. On a real stretch (synthetic/clean's first 80 s, its beat
///      model's centres) with 2 s of NaN in the middle, placeAndFloor on the
///      whole stretch is the union of placeAndFloor on each side alone (each
///      with its xStart), beat for beat; a centre on a missing sample is
///      dropped.
///   Sizes (the task file's): win 5000, stride 2500, pad 750, the R search
///   18 either side, the amplitude 15 either side, the dedup 37.5 samples.
///   F. No regression. flutter test test/ai_port on main (3db899a) before
///      this change: 121 passed, 1 skipped. After: the same, plus this test;
///      rate_engine_port_test.dart passes unchanged; decision_port_test.dart
///      passes on the new decision_golden_v2.json; flutter analyze: no new
///      issue (main has 1, valid_regexps in lib/services/input_rules.dart).
///
/// Result (18 December 2026, munji-app 3db899a plus this change, munji_ai
/// 0a368cb; the first run, nothing changed after it):
///   Sizes: win 5000, stride 2500, pad 750, locate 18, amplitude half 15,
///   dedup 37.5. As expected.
///   A. 26 cases, x one sample for each on the timeline; NaN 0 in 19, and
///      the 7 counts as listed. As expected.
///   B. 778 of 778 the same (752 windows, 26 flushes); 678 analysed spans,
///      9,053 beats; the updates per case as listed. As expected.
///   C. 11 of 11 the same. As expected.
///   D. 2 of 2 throw. As expected.
///   E. synthetic/clean's first 80 s, NaN at samples 9000 to 9499: 114
///      centres; the whole 91 beats, the left 42 and the right 49; the union
///      holds; a centre at 9200 (missing) dropped; no beat inside the NaN.
///      As expected.
///   F. flutter test test/ai_port: 127 passed, 1 skipped (121 and 1 before,
///      plus this file's 6); rate_engine_port_test.dart 6 of 6, unchanged;
///      decision_port_test.dart 27 of 27 on munji_ai 0a368cb's
///      decision_golden_v2.json; flutter analyze: the same 1 issue as main.
///      As expected.
///   Planted changes, each undone after: the R search 17 either side, not 18:
///   B 769 of 778. No run split at missing samples (as before 7-6b.0): B 767
///   of 778, C 0 of 11, the union in E fails.
void main() {
  final env = Platform.environment;
  final v2File = File(
    env['MUNJI_GOLDEN_V2'] ??
        '../../../munji-ai/exports/app_reference_golden_v2.json',
  );
  final dlFile = File(
    env['MUNJI_DL_GOLDEN'] ??
        '../../../munji-ai/exports/decision_golden_v2.json',
  );

  test('sizes', () {
    final t = BeatTrack();
    final sizes = {
      'win': t.win,
      'stride': t.stride,
      'pad': beatCheckPadN,
      'locate': qd.locateN,
      'amplitude half': re.rateAmpHalfN,
    };
    say('sizes: $sizes, dedup ${beatDedupSec * targetFs}');
    expect(sizes, {
      'win': 5000,
      'stride': 2500,
      'pad': 750,
      'locate': 18,
      'amplitude half': 15,
    });
    expect(beatDedupSec * targetFs, 37.5);
  });

  test('D. errors: a window too early, a centre outside its window', () {
    final x = Float64List(20000);
    var thrown = 0;
    final early = BeatTrack()..addWindow(x, 0, false, const []);
    try {
      early.addWindow(x, 2499, false, const []);
    } on ArgumentError {
      thrown++;
    }
    try {
      BeatTrack().addWindow(x, 0, true, const [100, 5000]);
    } on ArgumentError {
      thrown++;
    }
    say('D. errors: $thrown of 2 throw');
    expect(thrown, 2);
  });

  if (!v2File.existsSync() || !dlFile.existsSync()) {
    test(
      'beat track against the v2 goldens',
      () {},
      skip:
          'no golden file at ${v2File.path} or ${dlFile.path} (set '
          'MUNJI_GOLDEN_V2, MUNJI_DL_GOLDEN)',
    );
    return;
  }

  final v2 = jsonDecode(v2File.readAsStringSync()) as Map<String, dynamic>;
  final dl = jsonDecode(dlFile.readAsStringSync()) as Map<String, dynamic>;
  final cases = (v2['cases'] as List).cast<Map<String, dynamic>>();
  final dlCases = {
    for (final c in (dl['cases'] as List).cast<Map<String, dynamic>>())
      c['name'] as String: c,
  };

  // case name -> what the port gave and what munji-ai's calls hold
  final runs = <String, CaseRun>{};

  setUpAll(() {
    for (final c in cases) {
      final name = c['name'] as String;
      final input = c['input'] as Map<String, dynamic>;
      final sig = AiSignal(standInModels);
      feedEvents(
        sig,
        goldenEventList(
          base64.decode(input['packets_b64'] as String),
          input['arrivals'] as List,
          input['events'] as List,
        ),
      );
      sig.finish();
      final x = Float64List.fromList(sig.filtered);

      final track = BeatTrack();
      final got = <BeatUpdate>[];
      final rows = ((c['expected'] as Map<String, dynamic>)['beat'] as List)
          .cast<Map<String, dynamic>>();
      for (final row in rows) {
        final e = pyRound((row['t'] as num).toDouble() * targetFs);
        final usable = row['usable'] as bool;
        final centres = usable
            ? [for (final b in (row['beats'] as List).cast<List>()) b[0] as int]
            : <int>[];
        got.add(
          track.addWindow(
            Float64List.sublistView(x, 0, e),
            e - track.win,
            usable,
            centres,
          ),
        );
      }
      got.add(track.flush(x));

      final want = [
        for (final call in (dlCases[name]!['calls'] as List).cast<List>())
          if (call[0] == 'on_beat_check')
            (call[1] as List)[0] as Map<String, dynamic>,
      ];
      runs[name] = CaseRun(
        name,
        x,
        sig.timeline.samples,
        rows,
        got,
        want,
        windows: rows.length,
      );
    }
  });

  test('A. signal: one sample for each on the timeline; the NaN counts', () {
    const nan = {
      'synthetic/lead_off': 7496,
      'gap/packet_lost': 8,
      'gap/link_down': 15000,
      'gap/lead_off': 8744,
      'gap/lead_off_while_down': 15000,
      'gap/restart': 11248,
      'gap/charging': 15000,
    };
    final problems = <String>[];
    var zero = 0;
    for (final r in runs.values) {
      if (r.x.length != r.samples) {
        problems.add('${r.name}: x ${r.x.length}, timeline ${r.samples}');
      }
      final n = r.x.where((v) => v.isNaN).length;
      if (n == 0) zero++;
      if (n != (nan[r.name] ?? 0)) {
        problems.add('${r.name}: NaN $n, expected ${nan[r.name] ?? 0}');
      }
    }
    say(
      'A. signal: ${runs.length} cases, NaN 0 in $zero; '
      '${problems.isEmpty ? 'as expected' : problems.join('; ')}',
    );
    expect(runs.length, 26);
    expect(zero, 19);
    expect(problems, isEmpty);
  });

  test('B. updates: every beat check, in order', () {
    var total = 0, same = 0, windows = 0, flushes = 0, spans = 0, beats = 0;
    String? first;
    final perCase = <String, int>{};
    for (final r in runs.values) {
      perCase[r.name] = r.got.length;
      windows += r.windows;
      flushes++;
      for (var i = 0; i < r.got.length || i < r.want.length; i++) {
        total++;
        final u = i < r.got.length ? r.got[i] : null;
        final w = i < r.want.length ? r.want[i] : null;
        if (u != null) {
          spans += u.spans.length;
          beats += u.beats.length;
        }
        if (u != null && w != null && sameUpdate(u, w)) {
          same++;
        } else {
          first ??=
              '${r.name} t ${u?.t ?? w?['t']}: golden $w, port '
              '${u == null ? null : plain(u)}';
        }
      }
    }
    say(
      'B. updates: $same of $total the same ($windows windows, $flushes '
      'flushes); $spans analysed spans, $beats beats',
    );
    if (first != null) say('   first that differs: $first');
    const other = {
      'synthetic/af': 56,
      'synthetic/asystole': 20,
      'synthetic/brady': 32,
      'synthetic/profound': 32,
      'synthetic/svt': 32,
      'synthetic/svt_jitter': 32,
      'synthetic/pvc': 36,
      'synthetic/noise': 26,
      'synthetic/lead_off': 24,
      'synthetic/wct': 26,
      'synthetic/small': 12,
    };
    final wrongCount = [
      for (final MapEntry(:key, :value) in perCase.entries)
        if (value != (other[key] ?? 30)) '$key $value',
    ];
    if (wrongCount.isNotEmpty) say('   updates per case not as expected: $wrongCount');
    expect(total, 778);
    expect(same, 778);
    expect(windows, 752);
    expect(flushes, 26);
    expect(spans, 678);
    expect(beats, 9053);
    expect(wrongCount, isEmpty);
  });

  test('C. the 11 beat checks fixed in 7-6b.0', () {
    const fixed = [
      ('synthetic/lead_off', 130.0),
      ('synthetic/lead_off', 170.0),
      ('gap/packet_lost', 110.0),
      ('gap/link_down', 110.0),
      ('gap/lead_off', 110.0),
      ('gap/lead_off_while_down', 110.0),
      ('gap/restart', 110.0),
      ('gap/charging', 110.0),
      ('gap/link_down', 180.0),
      ('gap/lead_off_while_down', 180.0),
      ('gap/charging', 180.0),
    ];
    var same = 0;
    final notes = <String>[];
    for (final (name, t) in fixed) {
      final r = runs[name]!;
      final i = r.want.indexWhere((w) => (w['t'] as num).toDouble() == t);
      final u = i >= 0 && i < r.got.length ? r.got[i] : null;
      final ok = i >= 0 && u != null && u.t == t && sameUpdate(u, r.want[i]);
      final twelve = t != 180.0 || (u != null && u.beats.length == 12);
      if (ok && twelve) {
        same++;
      } else {
        notes.add(
          '$name at $t s: golden ${i >= 0 ? r.want[i] : null}, port '
          '${u == null ? null : plain(u)}',
        );
      }
    }
    say('C. fixed in 7-6b.0: $same of ${fixed.length} the same');
    for (final n in notes) {
      say('   $n');
    }
    expect(same, fixed.length);
  });

  test('E. NaN: each run placed on its own', () {
    final r = runs['synthetic/clean']!;
    const end = 20000, a = 9000, b = 9500; // 80 s, NaN for 2 s
    final x = Float64List.fromList(r.x.sublist(0, end));
    x.fillRange(a, b, double.nan);
    final centres = <int>{
      for (final row in r.rows)
        if (row['usable'] as bool &&
            pyRound((row['t'] as num).toDouble() * targetFs) <= end)
          for (final bt in (row['beats'] as List).cast<List>()) bt[0] as int,
    }.toList()..sort();
    final whole = placeAndFloor(x, centres);
    final left = placeAndFloor(Float64List.sublistView(x, 0, a), centres);
    final right = placeAndFloor(
      Float64List.sublistView(x, b, end),
      centres,
      xStart: b,
    );
    final union = [...left, ...right];
    final withMissing = placeAndFloor(x, [...centres, 9200]..sort());
    final inside = whole.where((p) => p >= a && p < b).length;
    say(
      'E. NaN: ${centres.length} centres; whole ${whole.length} beats, left '
      '${left.length} + right ${right.length}; the union '
      '${listSame(whole, union) ? 'holds' : 'differs'}; with a centre at '
      '9200 (missing) ${listSame(withMissing, whole) ? 'the same' : 'differs'}; '
      'beats inside the NaN $inside',
    );
    expect(left, isNotEmpty);
    expect(right, isNotEmpty);
    expect(listSame(whole, union), isTrue);
    expect(listSame(withMissing, whole), isTrue);
    expect(inside, 0);
  });
}

// ------------------------------------------------------------------ helpers

void say(String s) {
  // ignore: avoid_print
  print(s);
}

/// One case: its signal, the timeline's sample count, its beat rows, the
/// port's updates and munji-ai's on_beat_check arguments.
class CaseRun {
  CaseRun(
    this.name,
    this.x,
    this.samples,
    this.rows,
    this.got,
    this.want, {
    required this.windows,
  });

  final String name;
  final Float64List x;
  final int samples;
  final List<Map<String, dynamic>> rows;
  final List<BeatUpdate> got;
  final List<Map<String, dynamic>> want;
  final int windows;
}

/// An update and munji-ai's on_beat_check argument: t, beats, spans and
/// final, exactly.
bool sameUpdate(BeatUpdate u, Map<String, dynamic> w) {
  final spans = (w['spans'] as List).cast<List>();
  if ((w['t'] as num).toDouble() != u.t) return false;
  if (w['final'] != u.finalBefore) return false;
  if (!listSame(u.beats, (w['beats'] as List).cast<int>())) return false;
  if (spans.length != u.spans.length) return false;
  for (var i = 0; i < spans.length; i++) {
    if (spans[i][0] != u.spans[i].$1 || spans[i][1] != u.spans[i].$2) {
      return false;
    }
  }
  return true;
}

/// An update as munji-ai's argument reads.
Map<String, Object> plain(BeatUpdate u) => {
  't': u.t,
  'beats': u.beats,
  'spans': [
    for (final s in u.spans) [s.$1, s.$2],
  ],
  'final': u.finalBefore,
};

bool listSame(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
