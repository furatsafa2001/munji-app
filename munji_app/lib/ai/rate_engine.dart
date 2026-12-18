import 'dart:math' as math;
import 'dart:typed_data';

import 'p_wave.dart' show PWave;
import 'qrs_detect.dart' show detectQrs;
import 'rate_rules.dart';

// munji_ai/rules/rate_engine.py: analyse, one window of the model path (mV,
// never normalised) to a RateReport, as the app calls it: analyse(x, 250,
// p_wave=pw), from app_reference.py's _tick. munji-ai's code is the
// reference: where this file and it differ, this file is wrong.
//
// The rules from RR intervals to findings, the findings and RateReport are
// in rate_rules.dart; this file adds the beats (qrs_detect.dart), the gaps
// and the QRS width, and qrs_amplitudes_mv, which analyse does not use but
// beat_check.place_and_floor does (beat_track.dart, 7-6b). Not here:
// FAST_NARROW_LABEL (off, so no fast_narrow finding), gap_search
// (GAP_SEARCH off), ref_amp_mv, carry and template (not in the app's call),
// sliding_reports (the app runs the windows) and the wiring into AiSignal
// (7-6c).

// ------------------------------------------------------------------ config
// munji_ai/config.py and features/sqi.py, each with its source there.

/// config.ABSENCE_MAX_PTP_MV: a gap is quiet only if nothing inside it
/// reaches this, peak to valley (EC13 / IEC 60601-2-27 detect QRS from 0.5
/// mV).
const double absenceMaxPtpMv = 0.5;

/// config.GAP_TRIM_AFTER_SEC: a gap is read from this long after the beat
/// before (its T wave left out). Ours, the quiet-gap rule's own.
const double gapTrimAfterSec = 0.45;

/// config.GAP_TRIM_BEFORE_SEC: ... to this long before the beat after (its P
/// wave left out). Ours.
const double gapTrimBeforeSec = 0.25;

/// config.NARROW_QRS_MS: wide at or above (AHA adult tachyarrhythmia
/// algorithm, QRS >= 0.12 s).
const int narrowQrsMs = 120;

/// config.QRS_SEARCH_HALF_MS: width is searched over +/- this (the widest
/// clinical complexes: Wellens 1978).
const int qrsSearchHalfMs = 100;

/// features.sqi.MIN_DYNAMIC_RANGE: below this the window is flat, lead-off
/// or equipment, not signal.
const double minDynamicRange = 1e-3;

/// config.QRS_AMP_HALF_MS: a beat's size is read over +/- this (a QRS up to
/// 120 ms, the upper limit of a normal complex).
const int qrsAmpHalfMs = 60;

// Sample counts at 250 samples/s, as rate_engine.py derives them (int()
// truncates).

/// int(GAP_TRIM_AFTER_SEC x fs): 112.
final int gapTrimAfterN = (gapTrimAfterSec * targetFs).toInt();

/// int(GAP_TRIM_BEFORE_SEC x fs): 62.
final int gapTrimBeforeN = (gapTrimBeforeSec * targetFs).toInt();

/// max(1, int(QRS_SEARCH_HALF_MS / 1000 x fs)): 25.
final int widthHalfN = math.max(
  1,
  (qrsSearchHalfMs / 1000.0 * targetFs).toInt(),
);

/// max(1, int(0.040 x fs)): lobes closer than 40 ms are joined; 10.
final int widthBridgeN = math.max(1, (0.040 * targetFs).toInt());

/// max(1, int(QRS_AMP_HALF_MS / 1000 x fs)): 15 (qrs_amplitudes_mv).
final int rateAmpHalfN = math.max(
  1,
  (qrsAmpHalfMs / 1000.0 * targetFs).toInt(),
);

// ------------------------------------------------------------------ measure

/// rate_engine.long_gaps: every gap between the beats longer than
/// pauseWarningSec, the window's edges counting, in order: its ends
/// (samples: a beat, or the window's first or last sample), whether it is
/// quiet, and whether each end is a beat. Quiet: under absenceMaxPtpMv peak
/// to valley inside it, after trimming gapTrimAfterN after the beat before
/// and gapTrimBeforeN before the beat after (nothing at a window's edge).
List<({int start, int end, bool quiet, bool beatBefore, bool beatAfter})>
longGaps(List<double> x, List<int> peaks) {
  final edges = [0, ...peaks, x.length - 1];
  final out =
      <({int start, int end, bool quiet, bool beatBefore, bool beatAfter})>[];
  for (var i = 0; i < edges.length - 1; i++) {
    final g = (edges[i + 1] - edges[i]) / targetFs;
    if (g <= pauseWarningSec) continue;
    final a = edges[i] + (i > 0 ? gapTrimAfterN : 0);
    final b = edges[i + 1] - (i + 1 < edges.length - 1 ? gapTrimBeforeN : 0);
    final (lo, hi) = b > a ? (a, b) : (edges[i], edges[i + 1]);
    final quiet = !(hi > lo && _ptp(x, lo, hi) >= absenceMaxPtpMv);
    out.add((
      start: edges[i],
      end: edges[i + 1],
      quiet: quiet,
      beatBefore: i > 0,
      beatAfter: i + 1 < edges.length - 1,
    ));
  }
  return out;
}

/// rate_engine.qrs_amplitudes_mv: each peak's size, peak to valley of
/// x[max(0, p - rateAmpHalfN) : min(n, p + rateAmpHalfN + 1)] (the EC13
/// definition); 0.0 for an empty stretch, NaN when it holds a NaN (numpy's
/// ptp).
Float64List qrsAmplitudesMv(Float64List x, List<int> peaks) {
  final n = x.length;
  final amps = Float64List(peaks.length);
  for (var i = 0; i < peaks.length; i++) {
    final p = peaks[i];
    final a = math.max(0, p - rateAmpHalfN);
    final b = math.min(n, p + rateAmpHalfN + 1);
    if (b <= a) continue; // an empty stretch: 0.0
    var hi = x[a], lo = x[a];
    for (var j = a; j < b; j++) {
      final v = x[j];
      if (v.isNaN) {
        hi = lo = double.nan;
        break;
      }
      if (v > hi) hi = v;
      if (v < lo) lo = v;
    }
    amps[i] = hi - lo;
  }
  return amps;
}

/// rate_engine.qrs_widths_ms: each beat's width, ms, from the derivative
/// burst: |diff(x)| within widthHalfN of the peak, its width at 0.3 of its
/// own top, lobes closer than widthBridgeN joined. NaN where it cannot be
/// read.
Float64List qrsWidthsMs(List<double> x, List<int> peaks) {
  final n = x.length;
  final d = Float64List(n); // |diff(x, prepend=x[0])|: d[0] = 0
  for (var i = 1; i < n; i++) {
    d[i] = (x[i] - x[i - 1]).abs();
  }
  final widths = Float64List(peaks.length)
    ..fillRange(0, peaks.length, double.nan);
  for (var i = 0; i < peaks.length; i++) {
    final p = peaks[i];
    final a = math.max(0, p - widthHalfN), b = math.min(n, p + widthHalfN + 1);
    if (b - a < 3) continue;
    var top = 0; // argmax, the first if tied
    for (var j = 1; j < b - a; j++) {
      if (d[a + j] > d[a + top]) top = j;
    }
    final thr = 0.3 * d[a + top];
    if (thr <= 0) continue;
    var lo = top, hi = top;
    for (var j = top - 1; j >= 0; j--) {
      if (!(d[a + j] >= thr)) continue; // not in seg >= thr
      if (lo - j > widthBridgeN) break;
      lo = j;
    }
    for (var j = top + 1; j < b - a; j++) {
      if (!(d[a + j] >= thr)) continue; // not in seg >= thr
      if (j - hi > widthBridgeN) break;
      hi = j;
    }
    widths[i] = (hi - lo + 1) / targetFs * 1000.0;
  }
  return widths;
}

/// rate_engine._median_width: the median of the widths that could be read;
/// NaN under 2 beats or with none.
double _medianWidth(List<double> x, List<int> peaks) {
  if (peaks.length < 2) return double.nan;
  final w = [
    for (final v in qrsWidthsMs(x, peaks))
      if (!v.isNaN) v,
  ];
  return w.isEmpty ? double.nan : npMedian(w);
}

/// rate_engine.classify_width with config.QRS_UNCERTAIN_MS None (no
/// "uncertain" band): "wide" at or above narrowQrsMs, else "narrow"; "" if
/// not measured.
String classifyWidth(double qrsMs) {
  if (qrsMs.isNaN) return '';
  return qrsMs >= narrowQrsMs ? 'wide' : 'narrow';
}

/// rate_engine.analyse(x, 250, p_wave=pWave): one window's report.
///
/// [trace] goes to detectQrs: every decision of the detector, by name.
RateReport analyse(
  Float64List x, {
  PWave? pWave,
  void Function(String decision)? trace,
}) {
  final n = x.length;
  if (n == 0) throw ArgumentError('an empty window'); // np.ptp raises
  final dur = n / targetFs;

  // Digitally flat: below one step of the converter. Reported as asystole
  // and flagged, so the decision layer can say to check the device.
  if (_ptp(x, 0, n) < minDynamicRange || _std(x) < minDynamicRange) {
    final f = classifyGap(dur);
    return RateReport(
      flat: true,
      longestGapSec: dur,
      findings: [
        if (f != null)
          Finding(
            f.kind,
            f.severity,
            f.value,
            'flat trace; check the patch and the device',
          ),
      ],
    );
  }

  final (peaks, nRejected) = detectQrs(x, pWave: pWave, trace: trace);

  // Gaps include the window's edges. Only a quiet gap is a pause.
  var quiet = 0.0, unreadable = 0.0;
  (int, int)? gapAt;
  for (final g in longGaps(x, peaks)) {
    final sec = (g.end - g.start) / targetFs;
    if (!g.quiet) {
      unreadable = pyMax(unreadable, sec);
    } else if (sec > quiet) {
      quiet = sec;
      gapAt = (g.start, g.end);
    }
  }
  double longest;
  if (quiet != 0) {
    longest = quiet;
  } else {
    final edges = [0, ...peaks, n - 1];
    var widest = edges[1] - edges[0];
    for (var i = 2; i < edges.length; i++) {
      widest = math.max(widest, edges[i] - edges[i - 1]);
    }
    longest = widest / targetFs;
  }
  final findings = <Finding>[];
  final f = quiet != 0 ? classifyGap(quiet) : null;
  if (f != null) findings.add(f);

  RateReport partial() => RateReport(
    nBeats: peaks.length,
    nRejected: nRejected,
    peaks: peaks,
    longestGapSec: longest,
    unreadableGapSec: unreadable,
    gapAt: gapAt,
    findings: findings,
  );

  if (peaks.length < 2) return partial();
  final rr = [
    for (var i = 1; i < peaks.length; i++)
      if ((peaks[i] - peaks[i - 1]) / targetFs > 0)
        (peaks[i] - peaks[i - 1]) / targetFs,
  ];
  if (rr.isEmpty) return partial();
  final (more, held) = rateFindings(rr);
  final qrsMs = _medianWidth(x, peaks);
  findings.addAll(more);
  return RateReport(
    bpm: 60.0 / npMedian(rr),
    rrSec: rr,
    slowRunBpm: held.slowRunBpm,
    fastRunBpm: held.fastRunBpm,
    slowSustainedBpm: held.slowSustainedBpm,
    fastSustainedBpm: held.fastSustainedBpm,
    qrsMs: qrsMs,
    qrsClass: classifyWidth(qrsMs),
    nBeats: peaks.length,
    nRejected: nRejected,
    peaks: peaks,
    longestGapSec: longest,
    unreadableGapSec: unreadable,
    gapAt: gapAt,
    findings: findings,
  );
}

/// numpy's ptp of a[start:end): its largest value less its smallest.
double _ptp(List<double> a, int start, int end) {
  var hi = a[start], lo = a[start];
  for (var i = start + 1; i < end; i++) {
    if (a[i] > hi) hi = a[i];
    if (a[i] < lo) lo = a[i];
  }
  return hi - lo;
}

/// numpy's std: the mean ([npMean]), then the sum ([npSum]) of the squares
/// of x - mean, over n, then the square root.
double _std(List<double> x) {
  final m = npMean(x);
  final sq = Float64List(x.length);
  for (var i = 0; i < x.length; i++) {
    final d = x[i] - m;
    sq[i] = d * d;
  }
  return math.sqrt(npSum(sq) / x.length);
}
