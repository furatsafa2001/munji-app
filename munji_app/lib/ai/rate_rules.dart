import 'dart:typed_data';

// The rate rules of munji-ai, the arithmetic and none of the signal:
// munji_ai/rules/rate_engine.py (its findings, their kinds and levels, and
// the rules from RR intervals to findings) and munji_ai/rules/beat_check.py
// (the same rules on the beat model's beats, and the check before an alert).
// munji-ai's code is the reference: where this file and it differ, this file
// is wrong.
//
// Part 8-2 ports what the decision layer's beat check needs; the rate engine
// (7-6a: rate_engine.dart, qrs_detect.dart, p_wave.dart, beat_match.dart)
// builds on it, so it depends on nothing of the decision layer; 7-6b adds
// qrs_amplitudes_mv (rate_engine.dart) and beat_check's place_and_floor and
// BeatTrack (beat_track.dart). Not here yet: sliding_reports, the gap search,
// and RateReport's carry and gap_search.
//
// Every number is the same, bit for bit: Python's round (a tie to the even
// one), its float formatting, and numpy's sum (pairwise), mean and median
// are done here as they do them (at the end of this file).

// ------------------------------------------------------------------ config
// munji_ai/config.py, each with its source there.

/// config.TARGET_FS: samples per second.
const int targetFs = 250;

/// config.HR_BRADY: rate strictly below (info: the conventional definition;
/// warning: 2018 ACC/AHA/HRS; critical: 2018 ACC/AHA/HRS and NEWS2).
const Map<String, int> hrBrady = {'info': 60, 'warning': 50, 'critical': 40};

/// config.HR_TACHY: info and warning strictly above, critical at or above
/// (info: the conventional definition; warning: NEWS2; critical: AHA adult
/// tachyarrhythmia algorithm).
const Map<String, int> hrTachy = {'info': 100, 'warning': 110, 'critical': 150};

/// config.RATE_RUN_BEATS: the consecutive beats a rate finding is held over
/// (PhysioNet/CinC Challenge 2015 alarm definitions).
const Map<String, int> rateRunBeats = {'brady': 5, 'tachy': 17};

/// config.RATE_RUN_TRIM: the fraction of the longest and of the shortest
/// intervals dropped before a run's mean (bedside monitors' averaging).
const double rateRunTrim = 3 / 16;

/// config.PAUSE_WARNING_SEC: a pause is a gap strictly longer (2018
/// ACC/AHA/HRS, 2018 ESC syncope).
const double pauseWarningSec = 3.0;

/// config.ASYSTOLE_CRITICAL_SEC: asystole is a gap strictly longer (2018 ESC
/// syncope).
const double asystoleCriticalSec = 6.0;

/// config.NOTIFY_SUSTAIN_SEC: a notification finding is held this long
/// (MCOT, ARIC).
const double notifySustainSec = 30.0;

/// config.NOTIFY_BRADY_URGENT_BPM: sustained bradycardia, strictly below
/// (ARIC).
const int notifyBradyUrgentBpm = 40;

/// config.NOTIFY_BRADY_EMERGENT_BPM: profound bradycardia, at or below
/// (MCOT).
const int notifyBradyEmergentBpm = 30;

/// config.NOTIFY_TACHY_URGENT_BPM: sustained tachycardia, at or above (MCOT,
/// ARIC).
const int notifyTachyUrgentBpm = 180;

// ------------------------------------------------------------- the findings

/// rate_engine.py SEVERITY: ordered, the last the most urgent.
const List<String> severityOrder = ['info', 'warning', 'critical'];

/// rate_engine.py KINDS: kind -> (family, basis). The decision layer
/// confirms per family; the basis says who judges a finding ("rate": a
/// gate-accepted window; "absence": the leads on).
const Map<String, (String, String)> findingKinds = {
  'bradycardia': ('brady', 'rate'),
  'extreme_bradycardia': ('brady', 'rate'),
  'sustained_bradycardia': ('brady', 'rate'),
  'profound_bradycardia': ('brady', 'rate'),
  'tachycardia': ('tachy', 'rate'),
  'extreme_tachycardia': ('tachy', 'rate'),
  'sustained_tachycardia': ('tachy', 'rate'),
  'fast_narrow': ('fast_narrow', 'rate'),
  'pause': ('absence', 'absence'),
  'asystole': ('absence', 'absence'),
};

/// rate_engine.py NOTIFY: kind -> notification level (MCOT practice). Kinds
/// not listed are for the report only.
const Map<String, String> notifyOfKind = {
  'sustained_bradycardia': 'urgent',
  'profound_bradycardia': 'emergent',
  'sustained_tachycardia': 'urgent',
  'pause': 'urgent',
  'asystole': 'emergent',
};

/// rate_engine.py NOTIFY_LEVELS: ordered, mildest first.
const List<String> notifyLevels = ['urgent', 'emergent'];

/// rate_engine.py Finding: one observation about one window.
class Finding {
  const Finding(
    this.kind,
    this.severity, [
    this.value = double.nan,
    this.detail = '',
  ]);

  final String kind;
  final String severity;

  /// The measurement that triggered it.
  final double value;
  final String detail;

  String get family => findingKinds[kind]!.$1;

  /// "rate": needs a gate-accepted window. "absence": needs leads on.
  String get basis => findingKinds[kind]!.$2;

  /// "urgent" or "emergent" if this finding is sent; "" if report only.
  String get notify => notifyOfKind[kind] ?? '';

  /// Finding.__repr__.
  @override
  String toString() =>
      '$kind($severity${value.isNaN ? '' : ' ${pyFixed(value, 1)}'})';
}

/// rate_engine.py RateReport: everything the engine measured on one window,
/// NaN when not measured. report_from_beats fills the rates, the longest gap
/// and the findings; analyse (rate_engine.dart) every field. Not here: carry
/// (MEMORY_CARRY, off) and gap_search (GAP_SEARCH, off).
class RateReport {
  RateReport({
    this.bpm = double.nan,
    this.rrSec = const [],
    this.slowRunBpm = double.nan,
    this.fastRunBpm = double.nan,
    this.slowSustainedBpm = double.nan,
    this.fastSustainedBpm = double.nan,
    this.qrsMs = double.nan,
    this.qrsClass = '',
    this.nBeats = 0,
    this.nRejected = 0,
    this.longestGapSec = double.nan,
    this.unreadableGapSec = 0.0,
    this.gapAt,
    this.flat = false,
    List<Finding>? findings,
    this.peaks = const [],
  }) : findings = findings ?? [];

  /// Median rate, for display.
  final double bpm;

  /// The RR intervals, s.
  final List<double> rrSec;

  /// Slowest rate held for the brady run.
  final double slowRunBpm;

  /// Fastest rate held for the tachy run.
  final double fastRunBpm;

  /// Slowest rate held for 30 s.
  final double slowSustainedBpm;

  /// Fastest rate held for 30 s.
  final double fastSustainedBpm;

  /// The QRS width, ms (the median of the beats').
  final double qrsMs;

  /// "narrow" / "wide" / "" ("uncertain" only with config.QRS_UNCERTAIN_MS,
  /// which is None).
  final String qrsClass;

  /// The beats found.
  final int nBeats;

  /// Detector peaks below the EC13 floor.
  final int nRejected;

  /// Longest quiet gap.
  final double longestGapSec;

  /// Longest gap with activity inside.
  final double unreadableGapSec;

  /// Where the longest quiet gap is: (beat before, beat after), samples;
  /// null for none (Python's ()).
  final (int, int)? gapAt;

  /// Digitally flat.
  final bool flat;

  final List<Finding> findings;

  /// The beats found, samples from the window's start.
  final List<int> peaks;

  /// RateReport.severity: the most urgent of the findings' (severityOrder),
  /// the first if tied; "" with none.
  String get severity {
    if (findings.isEmpty) return '';
    var top = findings.first.severity;
    for (final f in findings) {
      final i = severityOrder.indexOf(f.severity);
      if (i < 0) throw StateError('severity ${f.severity} not in the order');
      if (i > severityOrder.indexOf(top)) top = f.severity;
    }
    return top;
  }

  /// RateReport.kinds: the findings' kinds.
  Set<String> kinds() => {for (final f in findings) f.kind};
}

// --------------------------------------------------------------- classify

/// rate_engine.py classify_rate: brady and tachy findings from the rates
/// held over each family's run.
List<Finding> classifyRate(double slowBpm, double fastBpm) {
  final out = <Finding>[];
  if (!slowBpm.isNaN) {
    if (slowBpm < hrBrady['critical']!) {
      out.add(Finding('extreme_bradycardia', 'critical', slowBpm));
    } else if (slowBpm < hrBrady['warning']!) {
      out.add(Finding('bradycardia', 'warning', slowBpm));
    } else if (slowBpm < hrBrady['info']!) {
      out.add(Finding('bradycardia', 'info', slowBpm));
    }
  }
  if (!fastBpm.isNaN) {
    if (fastBpm >= hrTachy['critical']!) {
      out.add(Finding('extreme_tachycardia', 'critical', fastBpm));
    } else if (fastBpm > hrTachy['warning']!) {
      out.add(Finding('tachycardia', 'warning', fastBpm));
    } else if (fastBpm > hrTachy['info']!) {
      out.add(Finding('tachycardia', 'info', fastBpm));
    }
  }
  return out;
}

/// rate_engine.py classify_sustained: notification findings from the rates
/// held for NOTIFY_SUSTAIN_SEC.
List<Finding> classifySustained(double slowBpm, double fastBpm) {
  final out = <Finding>[];
  final held = 'held ${pyFixed(notifySustainSec, 0)} s';
  if (!slowBpm.isNaN) {
    if (slowBpm <= notifyBradyEmergentBpm) {
      out.add(
        Finding(
          'profound_bradycardia',
          'critical',
          slowBpm,
          'heart rate ${pyFixed(slowBpm, 0)}, $held',
        ),
      );
    } else if (slowBpm < notifyBradyUrgentBpm) {
      out.add(
        Finding(
          'sustained_bradycardia',
          'critical',
          slowBpm,
          'heart rate ${pyFixed(slowBpm, 0)}, $held',
        ),
      );
    }
  }
  if (!fastBpm.isNaN && fastBpm >= notifyTachyUrgentBpm) {
    out.add(
      Finding(
        'sustained_tachycardia',
        'critical',
        fastBpm,
        'heart rate ${pyFixed(fastBpm, 0)}, $held',
      ),
    );
  }
  return out;
}

/// rate_engine.py classify_gap: pause or asystole for the longest beat-free
/// stretch in a window.
Finding? classifyGap(double gapSec) {
  if (gapSec.isNaN) return null;
  if (gapSec > asystoleCriticalSec) {
    return Finding(
      'asystole',
      'critical',
      gapSec,
      'no beat for ${pyFixed(gapSec, 1)} s',
    );
  }
  if (gapSec > pauseWarningSec) {
    return Finding(
      'pause',
      'warning',
      gapSec,
      'no beat for ${pyFixed(gapSec, 1)} s',
    );
  }
  return null;
}

/// rate_engine.py _trimmed_mean: the mean of [sortedRr] without the
/// round(n x trim) longest and shortest (at least one left).
double trimmedMean(List<double> sortedRr, double trim) {
  final n = sortedRr.length;
  // Python: k = round(0) = 0, then k = (0 - 1) // 2 = -1, and the empty
  // slice's mean is NaN
  if (n == 0) return double.nan;
  var k = pyRound(n * trim);
  if (n - 2 * k < 1) k = (n - 1) ~/ 2;
  return npMean(sortedRr, k, n - k);
}

/// rate_engine.py held_rates: (slowest, fastest) rate held over any
/// [nBeats] consecutive intervals, each run's rate 60 / its trimmed mean;
/// NaN when the window holds fewer than [nBeats] intervals.
(double, double) heldRates(
  List<double> rrSec,
  int nBeats, [
  double trim = rateRunTrim,
]) {
  if (nBeats < 1 || rrSec.length < nBeats) return (double.nan, double.nan);
  var k = pyRound(nBeats * trim);
  if (nBeats - 2 * k < 1) k = (nBeats - 1) ~/ 2;
  double? longest, shortest; // the largest and smallest mean over 0
  for (var i = 0; i + nBeats <= rrSec.length; i++) {
    final run = rrSec.sublist(i, i + nBeats)..sort();
    final m = npMean(run, k, nBeats - k);
    if (!(m > 0)) continue;
    longest = longest == null ? m : pyMax(longest, m);
    shortest = shortest == null ? m : pyMin(shortest, m);
  }
  if (longest == null || shortest == null) return (double.nan, double.nan);
  return (60.0 / longest, 60.0 / shortest);
}

/// rate_engine.py held_rates_for: (slowest, fastest) rate held over any run
/// of beats lasting [seconds] (from each beat, the fewest following
/// intervals that add up to at least that); NaN when none fits.
(double, double) heldRatesFor(
  List<double> rrSec,
  double seconds, [
  double trim = rateRunTrim,
]) {
  if (rrSec.isEmpty) return (double.nan, double.nan);
  // np.concatenate([[0.0], np.cumsum(rr)]): a running sum, in order
  final cs = <double>[0.0];
  for (final r in rrSec) {
    cs.add(cs.last + r);
  }
  var slow = double.nan, fast = double.nan;
  for (var i = 0; i < rrSec.length; i++) {
    final j = bisectLeft(cs, cs[i] + seconds);
    if (j > rrSec.length) break;
    final m = trimmedMean(rrSec.sublist(i, j)..sort(), trim);
    if (m <= 0) continue;
    final r = 60.0 / m;
    slow = slow.isNaN ? r : pyMin(slow, r);
    fast = fast.isNaN ? r : pyMax(fast, r);
  }
  return (slow, fast);
}

/// rate_engine.py rate_findings: every rate finding for one window's RR
/// intervals, and the held rates.
(
  List<Finding>,
  ({
    double slowRunBpm,
    double fastRunBpm,
    double slowSustainedBpm,
    double fastSustainedBpm,
  }),
)
rateFindings(List<double> rrSec) {
  final (slow, _) = heldRates(rrSec, rateRunBeats['brady']!);
  final (_, fast) = heldRates(rrSec, rateRunBeats['tachy']!);
  final (sSlow, sFast) = heldRatesFor(rrSec, notifySustainSec);
  return (
    [...classifyRate(slow, fast), ...classifySustained(sSlow, sFast)],
    (
      slowRunBpm: slow,
      fastRunBpm: fast,
      slowSustainedBpm: sSlow,
      fastSustainedBpm: sFast,
    ),
  );
}

// ------------------------------------------------------------- beat check

/// beat_check.py report_from_beats: the rate engine's own rules on given
/// beats (sample indices) in the window [start, end): the longest gap
/// (window edges included) and the rate runs.
RateReport reportFromBeats(
  List<int> beats,
  int start,
  int end, [
  int fs = targetFs,
]) {
  final b = [
    for (final x in beats)
      if (x >= start && x < end) x - start,
  ];
  final edges = [0, ...b, end - start - 1];
  var widest = edges[1] - edges[0];
  for (var i = 2; i < edges.length; i++) {
    final d = edges[i] - edges[i - 1];
    if (d > widest) widest = d;
  }
  final longestGapSec = widest / fs;
  final findings = <Finding>[];
  final f = classifyGap(longestGapSec);
  if (f != null) findings.add(f);
  if (b.length < 2) {
    return RateReport(longestGapSec: longestGapSec, findings: findings);
  }
  final rr = [for (var i = 1; i < b.length; i++) (b[i] - b[i - 1]) / fs];
  final (more, held) = rateFindings(rr);
  findings.addAll(more);
  return RateReport(
    bpm: 60.0 / npMedian(rr),
    slowRunBpm: held.slowRunBpm,
    fastRunBpm: held.fastRunBpm,
    slowSustainedBpm: held.slowSustainedBpm,
    fastSustainedBpm: held.fastSustainedBpm,
    longestGapSec: longestGapSec,
    findings: findings,
  );
}

/// beat_check.py check_findings: (kept, held). Each brady finding the beat
/// model's report gives no brady finding for is held; with [pause], also
/// each pause it gives no pause or asystole for; with [tachy], also each
/// tachycardia finding it gives no tachycardia finding for. Every other
/// finding is kept, an asystole always.
(List<Finding>, List<Finding>) checkFindings(
  List<Finding> findings,
  RateReport bmRep, {
  bool tachy = false,
  bool pause = true,
}) {
  final have = {for (final f in bmRep.findings) f.family};
  final kept = <Finding>[], held = <Finding>[];
  for (final f in findings) {
    if ((f.family == 'brady' && !have.contains('brady')) ||
        (pause && f.kind == 'pause' && !have.contains('absence')) ||
        (tachy && f.family == 'tachy' && !have.contains('tachy'))) {
      held.add(f);
    } else {
      kept.add(f);
    }
  }
  return (kept, held);
}

/// beat_check.py BeatUpdate: what one beat window adds to the rate check
/// (DecisionLayer.onBeatCheck).
class BeatUpdate {
  BeatUpdate(
    this.t, [
    this.beats = const [],
    this.spans = const [],
    this.finalBefore = -1,
  ]);

  /// Seconds: when the window ended.
  final double t;

  /// Samples that became final.
  final List<int> beats;

  /// (start, end) samples of the window, if analysed.
  final List<(int, int)> spans;

  /// Python's final: beats and spans are final before this sample.
  final int finalBefore;
}

// ------------------------------------------------ Python and numpy, exactly

/// Python's round(x) of a float: the nearest integer, a tie to the even one
/// (Dart's round takes a tie away from zero).
int pyRound(double x) {
  final r = x.roundToDouble();
  if ((r - x).abs() == 0.5 && r.remainder(2) != 0) {
    return (r - x.sign).toInt();
  }
  return r.toInt();
}

/// Python's round(x, digits) of a float: x's exact value rounded to
/// [digits] decimals, a tie to the even one, back to the nearest double.
double pyRoundTo(double x, int digits) {
  if (!x.isFinite) return x;
  final q = _pyRoundScaled(x, digits);
  if (q == BigInt.zero) return x.isNegative ? -0.0 : 0.0;
  return double.parse('${q}e-$digits');
}

/// Python's f'{x:.{digits}f}': x's exact value rounded to [digits]
/// decimals, a tie to the even one (Dart's toStringAsFixed takes the larger),
/// the sign kept, "nan" and "inf" as Python writes them.
String pyFixed(double x, int digits) {
  if (x.isNaN) return 'nan';
  if (x.isInfinite) return x > 0 ? 'inf' : '-inf';
  final q = _pyRoundScaled(x, digits).abs().toString().padLeft(digits + 1, '0');
  final sign = x.isNegative ? '-' : '';
  if (digits == 0) return '$sign$q';
  final cut = q.length - digits;
  return '$sign${q.substring(0, cut)}.${q.substring(cut)}';
}

/// x x 10^digits rounded to an integer, a tie to the even one, on x's exact
/// value (as CPython rounds and formats a float), worked out from the
/// double's bits.
BigInt _pyRoundScaled(double x, int digits) {
  final bits = ByteData(8)..setFloat64(0, x);
  final hi = bits.getUint32(0), lo = bits.getUint32(4);
  final negative = hi >> 31 == 1;
  final exponent = (hi >> 20) & 0x7FF;
  var mantissa = BigInt.from(hi & 0xFFFFF) << 32 | BigInt.from(lo);
  int e;
  if (exponent == 0) {
    e = -1074;
  } else {
    mantissa |= BigInt.one << 52;
    e = exponent - 1075;
  }
  // |x| = mantissa x 2^e exactly
  final scaled = mantissa * BigInt.from(10).pow(digits);
  BigInt q;
  if (e >= 0) {
    q = scaled << e;
  } else {
    final s = -e;
    q = scaled >> s;
    final r = scaled - (q << s);
    final half = BigInt.one << (s - 1);
    if (r > half || (r == half && q.isOdd)) q += BigInt.one;
  }
  return negative ? -q : q;
}

/// Python's max(a, b): b only when b > a.
double pyMax(double a, double b) => b > a ? b : a;

/// Python's min(a, b): b only when b < a.
double pyMin(double a, double b) => b < a ? b : a;

/// Python's bisect.bisect_left (numpy's searchsorted, side "left"): the
/// first place in sorted [a] whose value is not below [x].
int bisectLeft<T extends num>(List<T> a, T x) {
  var lo = 0, hi = a.length;
  while (lo < hi) {
    final mid = (lo + hi) ~/ 2;
    if (a[mid] < x) {
      lo = mid + 1;
    } else {
      hi = mid;
    }
  }
  return lo;
}

/// numpy's sum of a[start:end), pairwise as numpy adds a float64 array
/// (np.sum, add.reduce); 0 when empty.
double npSum(List<double> a, [int start = 0, int? end]) {
  final n = (end ?? a.length) - start;
  return n <= 0 ? 0.0 : _pairwiseSum(a, start, n);
}

/// numpy's mean of a[start:end): its sum, pairwise as numpy adds a float64
/// array, over the count; NaN when empty.
double npMean(List<double> a, [int start = 0, int? end]) {
  final n = (end ?? a.length) - start;
  if (n <= 0) return double.nan;
  return _pairwiseSum(a, start, n) / n;
}

/// numpy's median: the middle value, or with an even count the mean of the
/// two in the middle ((a + b) / 2, numpy's mean of two); NaN when empty.
double npMedian(List<double> a) {
  final n = a.length;
  if (n == 0) return double.nan;
  final s = List<double>.of(a)..sort();
  if (n.isOdd) return s[n ~/ 2];
  return (s[n ~/ 2 - 1] + s[n ~/ 2]) / 2;
}

/// numpy's pairwise_sum (loops_utils.h) of a[lo:lo + n]: under 8 values in
/// order; up to 128 in 8 running sums, then the rest in order; more, split
/// in two at a multiple of 8.
double _pairwiseSum(List<double> a, int lo, int n) {
  if (n < 8) {
    var res = -0.0;
    for (var i = 0; i < n; i++) {
      res += a[lo + i];
    }
    return res;
  }
  if (n <= 128) {
    final r = List<double>.generate(8, (j) => a[lo + j]);
    var i = 8;
    for (; i < n - (n % 8); i += 8) {
      for (var j = 0; j < 8; j++) {
        r[j] += a[lo + i + j];
      }
    }
    var res = ((r[0] + r[1]) + (r[2] + r[3])) + ((r[4] + r[5]) + (r[6] + r[7]));
    for (; i < n; i++) {
      res += a[lo + i];
    }
    return res;
  }
  var n2 = n ~/ 2;
  n2 -= n2 % 8;
  return _pairwiseSum(a, lo, n2) + _pairwiseSum(a, lo + n2, n - n2);
}
