import 'dart:math' as math;
import 'dart:typed_data';

import 'p_wave.dart' as pw;
import 'rate_rules.dart';

// munji_ai/rules/qrs_detect.py: detect_qrs, the R peaks of one window, with
// the decision rules of Pan-Tompkins++ (Imtiaz and Khan, arXiv 2211.03171)
// and munji-ai's own (its module docstring: the EC13 floor, re-learning, the
// patient's QRS size, the patient's own P wave). munji-ai's code is the
// reference: where this file and it differ, this file is wrong.
//
// Only the app's call: detect_qrs(x, 250, min_amp_mv=0.15,
// count_rejected=True, p_wave=pw), as rate_engine.detect_beats makes it.
// The switches as munji-ai has them ([switches]): P_WAVE_CHECK is on, every
// other one is off and is not here (T_WAVE_CHECK, MEMORY_TRUST,
// MEMORY_CARRY, SHAPE_CHECK, GAP_ANCHOR, TEMPLATE_GUARD, MUST_COUNT), and
// neither are ref_amp_mv, carry and template, which the app does not pass.
// So a candidate is always QRS-like and anchored, the patient's size is
// always fine (sized_ok), and the memory has its say as soon as it holds a
// size. The test fails if munji-ai's golden says otherwise.
//
// The filter's sos and zi are copied from the golden file's "filter"
// (exports/rate_engine_golden.json), as StreamFilter copies its own: scipy's
// last digit differs between machines (7-6.0), so they are not computed.
// The filtering loop is StreamFilter's (scipy's sosfilt) written again
// here; that duplication is on the list for task 10.

// ------------------------------------------------------------ the constants
// qrs_detect.py, each with its source there.

/// qrs_detect.BAND_HZ: the band-pass, Hz (Pan-Tompkins++; PT 5 to 15 Hz).
/// [sos] is its design at 250 samples/s, copied.
const List<double> bandHz = [5.0, 18.0];

/// qrs_detect.INTEGRATION_MS: the moving-window integration.
const double integrationMs = 150.0;

/// qrs_detect.REFRACTORY_MS: up to 260 bpm (Pan-Tompkins++; PT 200 ms).
const double refractoryMs = 231.0;

/// qrs_detect.T_WAVE_MS: search-back looks after the last QRS plus this.
const double tWaveMs = 360.0;

/// qrs_detect.SEARCHBACK_RR: x the mean of the last 8 RR intervals.
const double searchbackRr = 1.66;

/// qrs_detect.SEARCHBACK_SEC: Pan-Tompkins++, or 1 s, whichever first.
const double searchbackSec = 1.0;

/// qrs_detect.STALL_SEC: Pan-Tompkins++, no QRS for 1.4 s after a huge peak.
const double stallSec = 1.4;

/// qrs_detect.LEARN_SEC: the learning phase.
const double learnSec = 2.0;

/// qrs_detect.LOCATE_MS: R at the band-passed maximum within this.
const double locateMs = 75.0;

/// qrs_detect.AMP_HALF_MS: a candidate's size is read over +/- this.
const double ampHalfMs = 60.0;

/// qrs_detect.AMP_RECOVER_FRACTION: ours, a recovered beat is at least half
/// the usual QRS.
const double ampRecoverFraction = 0.5;

/// qrs_detect.AMP_MEMORY_RANGE: ours, only beats this close to the usual
/// size are remembered.
const List<double> ampMemoryRange = [0.5, 1.5];

/// qrs_detect.RR_MEMORY_RANGE: ours, ... and arriving at this fraction of
/// the mean RR.
const List<double> rrMemoryRange = [0.6, 1.6];

/// qrs_detect.MEMORY_LEN: the size memory keeps the last 8 beats.
const int memoryLen = 8;

/// config.QRS_MIN_AMP_MV, the min_amp_mv rate_engine.detect_beats passes: a
/// peak is a QRS only if larger than this, peak to valley (ANSI/AAMI EC13).
const double qrsMinAmpMv = 0.15;

/// The switches of qrs_detect.py and gap_search.py as this port assumes
/// them (the golden file's "switches"). Only P_WAVE_CHECK is on.
const Map<String, bool> switches = {
  'qrs_detect.T_WAVE_CHECK': false,
  'qrs_detect.MEMORY_TRUST': false,
  'qrs_detect.MEMORY_CARRY': false,
  'qrs_detect.P_WAVE_CHECK': true,
  'qrs_detect.SHAPE_CHECK': false,
  'qrs_detect.GAP_ANCHOR': false,
  'qrs_detect.TEMPLATE_GUARD': false,
  'qrs_detect.MUST_COUNT': false,
  'gap_search.GAP_SEARCH': false,
};

// Sample counts at 250 samples/s, as detect_qrs and _preprocess derive them
// (int() truncates).

/// int(REFRACTORY_MS / 1000 x fs): 57; also find_peaks' distance.
final int refractoryN = (refractoryMs / 1000.0 * targetFs).toInt();

/// int(LOCATE_MS / 1000 x fs): 18.
final int locateN = (locateMs / 1000.0 * targetFs).toInt();

/// int(AMP_HALF_MS / 1000 x fs): 15.
final int ampHalfN = (ampHalfMs / 1000.0 * targetFs).toInt();

/// int(LEARN_SEC x fs): 500.
final int learnN = (learnSec * targetFs).toInt();

/// int(STALL_SEC x fs): 350.
final int stallN = (stallSec * targetFs).toInt();

/// int(T_WAVE_MS / 1000 x fs): 90.
final int tWaveN = (tWaveMs / 1000.0 * targetFs).toInt();

/// int(0.5 x fs): a shorter x has no beats; 125.
final int shortestN = (0.5 * targetFs).toInt();

/// max(int(INTEGRATION_MS / 1000 x fs), 1): 37.
final int integrationN = math.max(
  (integrationMs / 1000.0 * targetFs).toInt(),
  1,
);

/// sosfiltfilt's default padding, 3 x (2 x sections + 1) with no section's
/// b2 or a2 zero (scipy): 15 at each end.
const int padLen = 15;

/// scipy.signal.butter(2, [5 / 125, 18 / 125], 'band', output='sos'): the
/// golden file's filter.sos, copied.
const List<List<double>> sos = [
  [
    0.021558362478181162,
    0.043116724956362325,
    0.021558362478181162,
    1.0,
    -1.577487038185882,
    0.7124648156843838,
  ],
  [1.0, -2.0, 1.0, 1.0, -1.8651932582589603, 0.8843520163559053],
];

/// scipy.signal.sosfilt_zi(sos): the golden file's filter.zi, copied.
const List<List<double>> zi = [
  [0.6173130985197739, -0.43361507522773984],
  [-0.6388714609979538, 0.6388714609979539],
];

final Float64List _sosFlat = Float64List.fromList([
  for (final row in sos) ...row,
]);
final Float64List _ziFlat = Float64List.fromList([
  for (final row in zi) ...row,
]);

// --------------------------------------------------------------- detection

/// qrs_detect.detect_qrs(x, 250, min_amp_mv=0.15, count_rejected=True,
/// p_wave=pWave): the R peaks of [x] (sorted, no repeats) and how many
/// otherwise accepted peaks the EC13 floor turned down.
///
/// [trace] is called with every decision, where detect_qrs notes it, by the
/// same name (qrs_detect.TRACE_EVENTS); it changes nothing.
(List<int>, int) detectQrs(
  Float64List x, {
  pw.PWave? pWave,
  void Function(String decision)? trace,
}) {
  final n = x.length;
  if (n < shortestN) return (const <int>[], 0);
  final (:bp, :integ) = _preprocess(x);
  final cand = _findPeaks(integ, math.max(refractoryN, 1));
  if (cand.isEmpty) return (const <int>[], 0);

  final learnEnd = math.min(math.max(learnN, 1), n);
  var thr1 = _max(integ, 0, learnEnd) / 3.0;
  var thr2 = 0.5 * npMean(integ, 0, learnEnd);
  var spk = thr1, npk = thr2;
  var rejected = 0;

  // r_at and amp have no side effects; each is worked out once a candidate.
  final rCache = Int32List(n)..fillRange(0, n, -1);
  final ampCache = Float64List(n);
  final ampDone = Uint8List(n);

  /// r_at: R at the largest |bp| within locateN of c, the first if tied.
  int rAt(int c) {
    if (rCache[c] >= 0) return rCache[c];
    final a = math.max(0, c - locateN), b = math.min(n, c + locateN + 1);
    var at = a;
    var top = bp[a].abs();
    for (var i = a + 1; i < b; i++) {
      final v = bp[i].abs();
      if (v > top) {
        top = v;
        at = i;
      }
    }
    return rCache[c] = at;
  }

  /// amp: the size of c, peak to valley of x within ampHalfN of its R.
  double amp(int c) {
    if (ampDone[c] == 1) return ampCache[c];
    final r = rAt(c);
    final a = math.max(0, r - ampHalfN), b = math.min(n, r + ampHalfN + 1);
    var hi = x[a], lo = x[a];
    for (var i = a + 1; i < b; i++) {
      if (x[i] > hi) hi = x[i];
      if (x[i] < lo) lo = x[i];
    }
    ampDone[c] = 1;
    return ampCache[c] = hi - lo;
  }

  bool bigEnough(int c) => amp(c) > qrsMinAmpMv;

  // P_WAVE_CHECK, with the P wave: the patient's own P wave is not a beat.
  bool pLike(int c) => pWave != null && pw.isP(x, rAt(c), pWave);

  void note(String what) => trace?.call(what);

  // The patient's QRS size: the last memoryLen beats accepted the normal
  // way that look like the patient's beat.
  final ampMem = <double>[];
  final qrs = <int>[];

  /// remember: a beat accepted the normal way enters the size memory if its
  /// size is near the usual one and it came at a plausible interval.
  void remember(int c) {
    final a = amp(c);
    if (ampMem.isNotEmpty) {
      final med = npMedian(ampMem);
      if (!(ampMemoryRange[0] * med <= a && a <= ampMemoryRange[1] * med)) {
        note('memory: not added, size');
        return;
      }
      if (qrs.length >= 3) {
        final rr = qrs[qrs.length - 1] - qrs[qrs.length - 2];
        final mrr = _meanDiff(qrs, math.max(0, qrs.length - 9), qrs.length - 1);
        if (!(rrMemoryRange[0] * mrr <= rr && rr <= rrMemoryRange[1] * mrr)) {
          note('memory: not added, interval');
          return;
        }
      }
    }
    note(ampMem.isNotEmpty ? 'memory: added' : 'memory: first');
    ampMem.add(a);
    if (ampMem.length > memoryLen) ampMem.removeAt(0);
  }

  /// like_this_patient: a recovered beat is at least half the usual QRS,
  /// once the memory holds a size.
  bool likeThisPatient(int c) =>
      ampMem.isEmpty || amp(c) >= ampRecoverFraction * npMedian(ampMem);

  /// mean_rr: the mean of the last 8 RR intervals; null under 2 beats.
  double? meanRr() => qrs.length >= 2
      ? _meanDiff(qrs, math.max(0, qrs.length - 9), qrs.length)
      : null;

  void accept(int c, {required bool fast}) {
    qrs.add(c);
    final v = integ[c];
    spk = fast ? (0.75 * v + 0.25 * spk) : (0.125 * v + 0.875 * spk);
  }

  /// relearn: the learning phase again on the 2 s before c; the old levels
  /// back if it finds nothing.
  void relearn(int c) {
    final saved = (spk, npk, thr1, thr2);
    final lo = math.max(0, c - learnN);
    thr1 = _max(integ, lo, c + 1) / 3.0;
    thr2 = 0.5 * npMean(integ, lo, c + 1);
    spk = thr1;
    npk = thr2;
    final start = qrs.isNotEmpty ? qrs.last + refractoryN : 0;
    final from = math.max(start, c - learnN);
    var found = 0;
    for (final r in [
      for (final k in cand)
        if (k >= from && k < c) k,
    ]) {
      if (qrs.isNotEmpty && r - qrs.last < refractoryN) {
        note('relearn: refractory');
        continue;
      }
      if (integ[r] > thr1 && bigEnough(r) && likeThisPatient(r) && !pLike(r)) {
        accept(r, fast: false);
        found++;
        note('accepted: relearn');
      } else if (trace != null) {
        note(
          integ[r] <= thr1
              ? 'relearn: threshold'
              : !bigEnough(r)
              ? 'relearn: floor'
              : !likeThisPatient(r)
              ? 'relearn: size rule'
              : 'relearn: P wave',
        );
      }
    }
    if (found == 0) {
      // Nothing of the patient's usual size: a real absence (or P waves
      // only). The old levels stay, so the threshold never drops to P-wave
      // size.
      note('relearn: undone');
      (spk, npk, thr1, thr2) = saved;
    }
  }

  for (var idx = 0; idx < cand.length; idx++) {
    final c = cand[idx];
    if (qrs.isNotEmpty && c - qrs.last < refractoryN) {
      note('refractory');
      continue;
    }
    final since = c - (qrs.isNotEmpty ? qrs.last : 0);
    if (since > stallN + learnN && integ[c] <= thr1) {
      relearn(c);
      thr1 = npk + 0.25 * (spk - npk);
      thr2 = 0.4 * thr1;
      if (qrs.isNotEmpty && c - qrs.last < refractoryN) {
        note('refractory');
        continue;
      }
    }
    final v = integ[c];
    final rr = qrs.isNotEmpty ? c - qrs.last : null;
    final mrr = meanRr();
    if (v > thr1) {
      // T_WAVE_CHECK is off (is_t is false) and the patient's size is not
      // known (sized_ok is true).
      if (bigEnough(c) && !pLike(c)) {
        accept(c, fast: false);
        remember(c);
        note('accepted: normal');
      } else {
        if (!bigEnough(c)) rejected++;
        npk = 0.125 * v + 0.875 * npk;
        if (trace != null) note(!bigEnough(c) ? 'floor' : 'P wave');
      }
    } else {
      var found = false;
      final longGap =
          rr != null &&
          (rr > searchbackSec * targetFs ||
              (mrr != null && mrr != 0 && rr > searchbackRr * mrr));
      if (longGap) {
        final lo = qrs.last + tWaveN;
        // the candidates after lo up to c; the largest, the first if tied
        var best = -1;
        for (var k = 0; k <= idx; k++) {
          final w = cand[k];
          if (w > lo && (best < 0 || integ[w] > integ[best])) best = w;
        }
        if (best >= 0) {
          final ref = <double>[
            for (var k = math.max(0, qrs.length - 3); k < qrs.length; k++)
              integ[qrs[k]],
            for (var k = idx + 1; k < math.min(cand.length, idx + 4); k++)
              integ[cand[k]],
          ];
          final thr3 = 0.5 * thr2 + 0.5 * npMean(ref);
          final stalled = rr > stallSec * targetFs;
          final over =
              integ[best] > thr3 || (stalled && integ[best] > 0.2 * thr2);
          if (over &&
              bigEnough(best) &&
              likeThisPatient(best) &&
              !pLike(best)) {
            accept(best, fast: true);
            found = true;
            note('accepted: search-back');
            if (best != c) note('search-back took another beat');
          } else if (trace != null) {
            note(
              !over
                  ? 'search-back: threshold'
                  : !bigEnough(best)
                  ? 'search-back: floor'
                  : !likeThisPatient(best)
                  ? 'search-back: size rule'
                  : 'search-back: P wave',
            );
            if (best != c) note('threshold');
          }
        } else {
          note('threshold');
        }
      } else {
        note('threshold');
      }
      if (!found) npk = 0.125 * v + 0.875 * npk;
    }
    thr1 = npk + 0.25 * (spk - npk);
    thr2 = 0.4 * thr1;
  }

  // np.unique of each accepted candidate's R: sorted, no repeats (two
  // candidates can share an R).
  final peaks = {for (final c in qrs) rAt(c)}.toList()..sort();
  return (peaks, rejected);
}

/// qrs_detect._preprocess: bp, the band-pass both ways ([bandPass]), and
/// integ, the squared derivative's moving average over integrationN samples
/// (np.convolve, 'same'). The derivative d is not kept: only the T-wave
/// check (off) reads it.
({Float64List bp, Float64List integ}) _preprocess(Float64List x) {
  final n = x.length;
  final bp = bandPass(x);

  // d[0] = 0, d[i] = bp[i] - bp[i - 1]; its squares.
  final dd = Float64List(n);
  for (var i = 1; i < n; i++) {
    final d = bp[i] - bp[i - 1];
    dd[i] = d * d;
  }
  // np.convolve(d * d, ones(w) / w, 'same'): integ[i] adds dd[k] x (1 / w)
  // for k from max(0, i - w ~/ 2) to min(n - 1, i + w ~/ 2). numpy adds these
  // through BLAS, in an order that differs between machines; here in
  // increasing k, so integ can differ from munji-ai's in its last bit. The
  // decisions are checked instead (the rate engine's test, its trace).
  final w = integrationN;
  final h = w ~/ 2;
  final each = 1.0 / w;
  final integ = Float64List(n);
  for (var i = 0; i < n; i++) {
    final a = math.max(0, i - h), b = math.min(n - 1, i + h);
    var sum = 0.0;
    for (var k = a; k <= b; k++) {
      sum += dd[k] * each;
    }
    integ[i] = sum;
  }
  return (bp: bp, integ: integ);
}

/// The band-pass of qrs_detect._preprocess: scipy.signal.sosfiltfilt(sos, x)
/// with its defaults, 5 to 18 Hz both ways. beat_check.place_and_floor reads
/// it too (beat_track.dart). Throws when x is not longer than padLen, as
/// scipy does.
Float64List bandPass(Float64List x) {
  final n = x.length;
  if (n <= padLen) {
    throw ArgumentError('x of $n samples: sosfiltfilt needs over $padLen');
  }
  // Odd padding: left 2 x[0] - x[15..1], right 2 x[n-1] - x[n-2..n-16].
  final m = n + 2 * padLen;
  final e = Float64List(m);
  final first = x[0], last = x[n - 1];
  for (var i = 0; i < padLen; i++) {
    e[i] = 2 * first - x[padLen - i];
    e[padLen + n + i] = 2 * last - x[n - 2 - i];
  }
  e.setRange(padLen, padLen + n, x);

  // Forward from zi x e[0], then backward over that output from zi x its
  // last value; each section as scipy's sosfilt runs it (StreamFilter's
  // loop).
  final s = _sosFlat;
  final z = Float64List(_ziFlat.length);
  for (var j = 0; j < z.length; j++) {
    z[j] = _ziFlat[j] * e[0];
  }
  for (var i = 0; i < m; i++) {
    var v = e[i];
    for (var c = 0, w = 0; c < s.length; c += 6, w += 2) {
      final y = s[c] * v + z[w];
      z[w] = s[c + 1] * v - s[c + 4] * y + z[w + 1];
      z[w + 1] = s[c + 2] * v - s[c + 5] * y;
      v = y;
    }
    e[i] = v;
  }
  final newest = e[m - 1];
  for (var j = 0; j < z.length; j++) {
    z[j] = _ziFlat[j] * newest;
  }
  for (var i = m - 1; i >= 0; i--) {
    var v = e[i];
    for (var c = 0, w = 0; c < s.length; c += 6, w += 2) {
      final y = s[c] * v + z[w];
      z[w] = s[c + 1] * v - s[c + 4] * y + z[w + 1];
      z[w + 1] = s[c + 2] * v - s[c + 5] * y;
      v = y;
    }
    e[i] = v;
  }
  return Float64List.fromList(e.sublist(padLen, padLen + n));
}

/// scipy.signal.find_peaks(v, distance=distance): the local maxima, a flat
/// top at its middle ((left + right) ~/ 2), then the distance rule, the
/// highest first. The order of the heights is a stable sort, so of two equal
/// heights the later goes first (numpy's argsort on short lists); exact ties
/// are not expected.
List<int> _findPeaks(Float64List v, int distance) {
  // scipy.signal._peak_finding_utils._local_maxima_1d
  final peaks = <int>[];
  final iMax = v.length - 1;
  var i = 1;
  while (i < iMax) {
    if (v[i - 1] < v[i]) {
      var ahead = i + 1;
      while (ahead < iMax && v[ahead] == v[i]) {
        ahead++;
      }
      if (v[ahead] < v[i]) {
        peaks.add((i + ahead - 1) ~/ 2);
        i = ahead;
      }
    }
    i++;
  }
  // scipy.signal._peak_finding_utils._select_by_peak_distance
  final count = peaks.length;
  final order = List<int>.generate(count, (j) => j)
    ..sort((a, b) {
      final va = v[peaks[a]], vb = v[peaks[b]];
      return va < vb ? -1 : (va > vb ? 1 : a - b);
    });
  final keep = List<bool>.filled(count, true);
  for (var o = count - 1; o >= 0; o--) {
    final j = order[o];
    if (!keep[j]) continue;
    for (var k = j - 1; k >= 0 && peaks[j] - peaks[k] < distance; k--) {
      keep[k] = false;
    }
    for (var k = j + 1; k < count && peaks[k] - peaks[j] < distance; k++) {
      keep[k] = false;
    }
  }
  return [
    for (var j = 0; j < count; j++)
      if (keep[j]) peaks[j],
  ];
}

/// numpy's max of a[start:end): the largest value.
double _max(Float64List a, int start, int end) {
  var top = a[start];
  for (var i = start + 1; i < end; i++) {
    if (a[i] > top) top = a[i];
  }
  return top;
}

/// np.mean(np.diff(q[start:end])) on integer beats: exact sums, over the
/// count, as numpy's float64 mean of whole numbers.
double _meanDiff(List<int> q, int start, int end) {
  var sum = 0;
  for (var i = start + 1; i < end; i++) {
    sum += q[i] - q[i - 1];
  }
  return sum / (end - start - 1);
}
