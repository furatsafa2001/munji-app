import 'dart:math' as math;
import 'dart:typed_data';

import 'qrs_detect.dart' show bandPass, locateN, qrsMinAmpMv;
import 'rate_engine.dart' show qrsAmplitudesMv;
import 'rate_rules.dart' show BeatUpdate, bisectLeft, pyRound, targetFs;

// munji_ai/rules/beat_check.py: place_and_floor, _place_run and BeatTrack,
// the beat model's beats for the rate check, kept as the beat windows arrive
// (signal side). munji-ai's code is the reference: where this file and it
// differ, this file is wrong.
//
// Not here: check_findings and report_from_beats (the decision layer's side)
// and the wiring into AiSignal (7-6c).

// ------------------------------------------------------------------ config
// munji_ai/config.py, each with its source there.

/// config.WINDOW_SEC["beat"]: the beat window, 20 s (Sensors 2026, MDPI
/// 26/2/513).
const double beatWindowSec = 20.0;

/// config.WINDOW_STRIDE_SEC["beat"]: a beat window every 10 s (50% overlap,
/// beats near edges get a second chance).
const double beatStrideSec = 10.0;

/// config.BEAT_DEDUP_SEC: two beats closer than this are one (beat windows
/// overlap, so a beat arrives twice with its time shifted by a few ms).
const double beatDedupSec = 0.15;

/// config.BEAT_CHECK_PAD_SEC: each beat is placed on the signal band-passed
/// over this much either side of it (the same band-pass as over the whole
/// recording, to about 1e-14: tests/test_beat_check.py).
const double beatCheckPadSec = 3.0;

/// int(round(BEAT_CHECK_PAD_SEC x fs)): 750.
final int beatCheckPadN = pyRound(beatCheckPadSec * targetFs);

// ------------------------------------------------------------------ the beats

/// beat_check.place_and_floor: R at the largest 5-18 Hz band-passed value
/// within 75 ms (locateN) of each centre, then only beats over the EC13
/// floor (qrsMinAmpMv). [x]: the signal (model path, millivolts) whose first
/// sample is sample [xStart] of the recording; [centres] and the result:
/// sample indices of the recording, the result sorted within each run.
///
/// Centres outside x are dropped. Missing samples (NaN): a centre on one is
/// dropped, and each run of samples between them is placed on its own, so
/// the band-pass and the floor never read a missing sample.
List<int> placeAndFloor(Float64List x, List<int> centres, {int xStart = 0}) {
  final n = x.length;
  var c = [
    for (final v in centres)
      if (v - xStart >= 0 && v - xStart < n) v - xStart,
  ];
  if (c.isEmpty) return <int>[];
  final missing = <int>[
    for (var i = 0; i < n; i++)
      if (!x[i].isFinite) i,
  ];
  if (missing.isEmpty) {
    return [for (final r in _placeRun(x, c)) r + xStart];
  }
  c = [
    for (final v in c)
      if (x[v].isFinite) v,
  ];
  // np.searchsorted(missing, c): beats between the same two missing samples
  final run = [for (final v in c) bisectLeft(missing, v)];
  final runs = run.toSet().toList()..sort(); // np.unique
  final out = <int>[];
  for (final k in runs) {
    final a = k > 0 ? missing[k - 1] + 1 : 0;
    final b = k < missing.length ? missing[k] : n;
    final ck = [
      for (var i = 0; i < c.length; i++)
        if (run[i] == k) c[i] - a,
    ];
    for (final r in _placeRun(Float64List.sublistView(x, a, b), ck)) {
      out.add(r + a + xStart);
    }
  }
  return out;
}

/// beat_check._place_run: placeAndFloor on a stretch with no missing sample;
/// [c], the centres, and the result: samples of [x].
List<int> _placeRun(Float64List x, List<int> c) {
  final n = x.length;
  final lo = math.max(0, c.reduce(math.min) - beatCheckPadN);
  final hi = math.min(n, c.reduce(math.max) + beatCheckPadN + 1);
  final bp = bandPass(Float64List.sublistView(x, lo, hi));
  for (var i = 0; i < bp.length; i++) {
    bp[i] = bp[i].abs();
  }
  final half = locateN;
  final r = <int>{};
  for (final v in c) {
    final k = v - lo;
    final a = math.max(0, k - half);
    final b = math.min(bp.length, k + half + 1);
    // np.argmax: the first maximum
    var at = a;
    for (var j = a + 1; j < b; j++) {
      if (bp[j] > bp[at]) at = j;
    }
    r.add(lo + at);
  }
  final sorted = r.toList()..sort(); // np.unique
  final amps = qrsAmplitudesMv(x, sorted);
  return [
    for (var i = 0; i < sorted.length; i++)
      if (amps[i] > qrsMinAmpMv) sorted[i],
  ];
}

/// beat_check.BeatTrack: the beat model's beats for the rate check, kept as
/// the beat windows arrive (signal side).
class BeatTrack {
  /// int(round(WINDOW_SEC["beat"] x fs)): 5000.
  final int win = pyRound(beatWindowSec * targetFs);

  /// int(round(WINDOW_STRIDE_SEC["beat"] x fs)): 2500.
  final int stride = pyRound(beatStrideSec * targetFs);

  /// Beat centres not final yet, sorted.
  List<int> _waiting = [];

  /// The last centre kept (dedup).
  double _lastKept = double.negativeInfinity;

  int? _lastStart;

  /// The first sample the next window's or flush's placeAndFloor can read
  /// (L1): every beat still waiting, and every beat of the next window, is
  /// at or after lastStart + stride, and placeAndFloor reads no further
  /// than [beatCheckPadN] before a beat. 0 before the first window.
  int get keepFrom {
    final last = _lastStart;
    return math.max(0, (last == null ? 0 : last + stride) - beatCheckPadN);
  }

  /// One beat window, every one in order on the 10 s grid, analysed or not.
  /// [x]: the signal so far (its first sample is sample [xStart] of the
  /// recording; it must reach past the window's end); [start]: the window's
  /// first sample; [analysed]: the beat model ran on it; [centres]: its
  /// beats (sample indices of the recording). Throws ArgumentError when a
  /// window comes before the last start + stride, or a centre of an
  /// analysed window is outside it.
  BeatUpdate addWindow(
    Float64List x,
    int start,
    bool analysed,
    List<int> centres, {
    int xStart = 0,
  }) {
    final last = _lastStart;
    if (last != null && start < last + stride) {
      throw ArgumentError(
        'beat windows must come in order, $stride samples apart: $start '
        'after $last',
      );
    }
    _lastStart = start;
    final spans = <(int, int)>[];
    if (analysed) {
      if (centres.isNotEmpty &&
          (centres.reduce(math.min) < start ||
              centres.reduce(math.max) >= start + win)) {
        throw ArgumentError('a beat centre outside its window');
      }
      spans.add((start, start + win));
      _waiting = [..._waiting, ...centres]..sort();
    }
    final finalBefore = start + stride; // later windows start here or after
    return BeatUpdate(
      (start + win) / targetFs,
      _finalise(x, finalBefore, xStart),
      spans,
      finalBefore,
    );
  }

  /// The end of the session: every beat left is final.
  BeatUpdate flush(Float64List x, {int xStart = 0}) {
    final end = xStart + x.length;
    return BeatUpdate(end / targetFs, _finalise(x, null, xStart), [], end);
  }

  List<int> _finalise(Float64List x, int? until, int xStart) {
    final n = until == null ? _waiting.length : bisectLeft(_waiting, until);
    final ready = _waiting.sublist(0, n);
    _waiting = _waiting.sublist(n);
    final kept = <int>[];
    for (final c in ready) {
      if (c > _lastKept + beatDedupSec * targetFs) {
        kept.add(c);
        _lastKept = c.toDouble();
      }
    }
    return placeAndFloor(x, kept, xStart: xStart);
  }
}
