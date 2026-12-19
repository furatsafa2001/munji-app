import 'dart:collection';
import 'dart:typed_data';

import 'beat_match.dart' as bm;
import 'beat_track.dart' show beatDedupSec;
import 'decision_layer.dart'
    show rulesStrideSec, rulesWindowSec, vtMinBpm, vtSustainedSec;
import 'qrs_detect.dart' show detectQrs;
import 'rate_rules.dart';

// The fast narrow rhythm, munji_ai/rules/fast_narrow.py of munji-ai: a
// sudden fast regular rhythm with the patient's usual beat shape (possible
// SVT). munji-ai's code is the reference: where this file and it differ,
// this file is wrong.
//
// Here:
// - Event (FastNarrowEvent), what the tracker hands on to the decision layer
//   (decision_layer.dart onFastNarrow).
// - The tracker (FastNarrowTracker, task 7-7a), ported line by line, with
//   its measurements (afScore, organizedRr, longestRun) and its runs
//   (_Runs). Its beats come from detectQrs (rate_engine.detect_beats with
//   the app's switches, no P wave); the template's match and unlike from
//   beat_match.dart.
//
// Switches off in munji-ai, not ported: the template update
// (config.TEMPLATE_UPDATE, beat_match.TemplateUpdater). A tracker made with
// update true or an updater state throws UnsupportedError, as the decision
// layer's switches do; the updater's steps (_to_updater, the updater's match
// and its template events) are not here.
//
// numpy, as munji-ai computes it: medians, means and sums as npMedian,
// npMean and npSum; np.rint half to even; np.arange's grid as numpy makes
// it (_orgGrid); searchsorted as bisectLeft; argmax the first maximum; a
// mean of booleans the count over n; the order of the floating point work
// as Python's, so the info values come out exactly.
//
// Next (7-7b): the tracker in AiSignal, restarted at gaps, with
// tracker_template for patch-on.

/// fast_narrow.py Event: what the tracker hands on.
class FastNarrowEvent {
  const FastNarrowEvent(this.kind, this.t, [this.info = const {}]);

  /// "alert", "report" or "template".
  final String kind;

  /// The decision's time (seconds since the patch went on).
  final double t;

  /// The numbers behind it: doubles (NaN: not known), vt_run an int,
  /// organized a bool. A template event's: {'template': bm.Template}.
  final Map<String, Object?> info;
}

// ----------------------------------------------------------- the settings
// The rules' settings: the same values as munji-ai's
// experiments/fast_narrow_template.py, where each one's source is given
// (docs/fast_narrow_rhythm.md).

/// fast_narrow.FAST_BPM = float(config.FAST_NARROW_BPM): alert and report.
const double fastBpm = 150.0;

/// fast_narrow.SVT_BPM: the SVT definition, the run the report and
/// regularity read.
const double svtBpm = 100.0;

/// fast_narrow.SUSTAIN = float(config.VT_SUSTAINED_SEC): the 30 s decision
/// window; episodes re-arm after it.
const double sustain = vtSustainedSec;

/// fast_narrow.SHARE: the beats keeping the template.
const double shareMin = 0.80;

/// fast_narrow.VT_RUN: consecutive beats unlike the template, VT.
const int vtRun = 3;

/// fast_narrow.STABILITY_MS: regular (Brugada 1998).
const double stabilityMs = 40.0;

/// fast_narrow.ONSET_DROP: an abrupt start, and mirrored, an abrupt end
/// (Brugada 1998).
const double onsetDrop = 0.09;

/// fast_narrow.RUN_RR: the intervals in the running rate that starts a run.
const int runRr = 4;

/// fast_narrow.ONSET_BEFORE: the intervals the onset (and the end) is
/// measured against.
const int onsetBefore = 8;

/// fast_narrow.LZ_SEC: the Lorenz plot's span, in seconds (Sarkar 2008).
const double lzSec = 120.0;

/// fast_narrow.LZ_BIN: the Lorenz plot's bin, in seconds.
const double lzBin = 0.025;

/// fast_narrow.LZ_RANGE: the Lorenz plot's range, in seconds.
const double lzRange = 0.500;

/// fast_narrow.LZ_ZERO: the zero segment, +- this, in seconds.
const double lzZero = 0.075;

/// fast_narrow.LZ_MIN: the fewest points.
const int lzMin = 30;

/// fast_narrow.LZ_RR_MIN: an interval under this is left out, in seconds.
const double lzRrMin = 0.220;

/// fast_narrow.LZ_AF: a score over this is AF.
const double lzAf = 0.0;

/// fast_narrow.ORG_P: the atrial cycles tried, from and to, in seconds (our
/// choices).
const ({double lo, double hi}) orgP = (lo: 0.171, hi: 0.400);

/// fast_narrow.ORG_STEP: their step, in seconds.
const double orgStep = 0.002;

/// fast_narrow.ORG_TOL: within this of a multiple, in seconds.
const double orgTol = 0.030;

/// fast_narrow.ORG_KMAX: the largest multiple.
const int orgKmax = 4;

/// fast_narrow.ORG_COVER: the share of the intervals on multiples.
const double orgCover = 0.80;

/// fast_narrow.ORG_SHARE: the share each of two multiples holds at least.
const double orgShare = 0.15;

/// fast_narrow.ORG_MIN_RR: the fewest intervals.
const int orgMinRr = 12;

/// fast_narrow.KEEP_SEC: the beats and decisions kept, in seconds.
const double keepSec = 180.0;

/// fast_narrow.KEEP_BEATS: and never fewer beats than this (onset: 12 back,
/// end: 4 + 8).
const int keepBeats = 20;

/// config.TEMPLATE_UPDATE: off in munji-ai, not ported (the header).
const bool templateUpdate = false;

/// fast_narrow._ORG_GRID = np.arange(ORG_P[0], ORG_P[1] + 1e-9, ORG_STEP),
/// as numpy makes it: n = ceil((stop - start) / step) values, the i-th
/// start + i x d with d = (start + step) - start; 115 values.
/// (start + i x step differs from numpy in 107 of them.)
final Float64List _orgGrid = () {
  const start = 0.171, stop = 0.400 + 1e-9, step = orgStep;
  final n = ((stop - start) / step).ceil();
  final d = (start + step) - start;
  return Float64List.fromList([for (var i = 0; i < n; i++) start + i * d]);
}();

// ------------------------------------------------------------ measurements

/// fast_narrow.af_score: the Lorenz plot AF score of a series of RR
/// intervals (seconds): occupied [lzBin] bins outside the +-[lzZero] zero
/// segment less the points inside it, per point. -1: every point at the
/// origin; over 0: AF. NaN with fewer than [lzMin] points.
double afScore(List<double> rr) {
  final n = rr.length;
  if (n < lzMin + 2) return double.nan;
  final xs = <double>[], ys = <double>[];
  for (var j = 0; j < n - 2; j++) {
    // x = d[1:], y = d[:-1] of d = diff(rr), kept where the three
    // intervals are over LZ_RR_MIN
    if (rr[j] > lzRrMin && rr[j + 1] > lzRrMin && rr[j + 2] > lzRrMin) {
      xs.add(rr[j + 2] - rr[j + 1]);
      ys.add(rr[j + 1] - rr[j]);
    }
  }
  if (xs.length < lzMin) return double.nan;
  const lim = lzRange - 1e-9;
  final occupied = <int>{};
  var zeros = 0;
  for (var j = 0; j < xs.length; j++) {
    final x = xs[j], y = ys[j];
    if (x.abs() <= lzZero && y.abs() <= lzZero) {
      zeros++;
      continue;
    }
    final bx = (_clip(x, -lim, lim) / lzBin).floor();
    final by = (_clip(y, -lim, lim) / lzBin).floor();
    occupied.add(bx * 1000 + by);
  }
  return (occupied.length - zeros).toDouble() / xs.length;
}

/// fast_narrow.organized_rr: do the intervals sit on whole multiples (1 to
/// [orgKmax]) of one atrial cycle of 171 to 400 ms, within [orgTol], for
/// [orgCover] of them, with at least two multiples each holding
/// [orgShare]? (Atrial tachycardia or flutter with variable conduction.)
bool organizedRr(List<double> rr) {
  final n = rr.length;
  if (n < orgMinRr) return false;
  final g = _orgGrid;
  // cov = fit.mean(axis=1): the count over n; b its argmax, the first
  var b = -1;
  var best = double.negativeInfinity;
  for (var a = 0; a < g.length; a++) {
    var count = 0;
    for (var j = 0; j < n; j++) {
      if (_fits(rr[j], g[a])) count++;
    }
    final cov = count / n;
    if (cov > best) {
      best = cov;
      b = a;
    }
  }
  // np.unique(k[b][fit[b]], return_counts=True): counts by value
  final counts = <double, int>{};
  for (var j = 0; j < n; j++) {
    if (_fits(rr[j], g[b])) {
      final k = _rint(rr[j] / g[b]);
      counts[k] = (counts[k] ?? 0) + 1;
    }
  }
  final held = counts.values.where((c) => c / n >= orgShare).length;
  return best >= orgCover && held >= 2;
}

/// fit: k = rint(r / p) is 1 to [orgKmax] and |r - k p| <= [orgTol].
bool _fits(double r, double p) {
  final k = _rint(r / p);
  return k >= 1 && k <= orgKmax && (r - k * p).abs() <= orgTol;
}

/// fast_narrow.longest_run: the longest run of true.
int longestRun(Iterable<bool> flags) {
  var best = 0, cur = 0;
  for (final f in flags) {
    cur = f ? cur + 1 : 0;
    if (cur > best) best = cur;
  }
  return best;
}

/// np.rint: the nearest whole number, a tie to the even one.
double _rint(double x) => pyRound(x).toDouble();

/// np.clip of one value.
double _clip(double x, double lo, double hi) => x < lo ? lo : (x > hi ? hi : x);

/// np.diff.
List<double> _diff(List<double> a) => [
  for (var i = 0; i + 1 < a.length; i++) a[i + 1] - a[i],
];

// ----------------------------------------------------------------- the runs

/// fast_narrow._Runs: runs of the running rate (median of the last [runRr]
/// intervals) above one line, beat by beat: where each started and how
/// sharply (the cycle length against the median of the [onsetBefore]
/// intervals before), the newest fast beat, and, for the report, where each
/// ended.
class _Runs {
  _Runs(this.line, this.trackEnds);

  final double line;
  final bool trackEnds;

  /// Start of the run in progress (stream index), -1: none.
  int s0 = -1;

  /// Newest beat that was in a run.
  int lastFast = -1;

  /// The run it was in.
  int lastFastS0 = -1;

  /// Run start -> drop (NaN: not enough beats before), in the order added.
  final Map<int, double> drop = {};

  /// Run start -> its last beat, once it has ended, in the order added.
  final Map<int, int> ended = {};

  void add(int i, double runI, double Function() dropI) {
    final fast = runI.isFinite && 60.0 / runI > line;
    if (fast) {
      if (s0 < 0) {
        s0 = i;
        drop[i] = dropI();
      }
      lastFast = i;
      lastFastS0 = s0;
    } else {
      if (s0 >= 0 && trackEnds) ended[s0] = i - 1;
      s0 = -1;
    }
  }

  /// Start of the newest run with a beat in the last [sustain] s, or -1. A
  /// beat no longer kept ([keptFrom]: the oldest kept) is minutes old: none.
  int newest(double Function(int) tsOf, double tEnd, int keptFrom) {
    if (lastFast < keptFrom || tsOf(lastFast) <= tEnd - sustain) return -1;
    return lastFastS0;
  }
}

/// A report entry: its decision's time, its state (true, false, or null
/// while it waits for its run to end), its run over 100's start, its info.
typedef _ReportEntry = ({
  double t,
  bool? state,
  int s0,
  Map<String, Object?> info,
});

// -------------------------------------------------------------- the tracker

/// fast_narrow.FastNarrowTracker: one patient, one wear. [push] samples
/// (model path, millivolts, at [fs]) as they come; [finish] at the end of
/// the wear. Times are seconds since the first sample pushed.
///
/// [template]: the patient's template from patch-on, or null to learn one
/// (a "template" event when it is). [trace]: a list the tracker appends one
/// map a step to, as munji-ai's (learn, end, match, decide; NaN stays NaN,
/// None is null); null keeps nothing. [update] true or an [updaterState]:
/// the template update, not ported (UnsupportedError).
class FastNarrowTracker {
  FastNarrowTracker({
    this.fs = targetFs,
    this.step = rulesStrideSec,
    this.template,
    bool? update,
    Map<String, Object?>? updaterState,
    this.trace,
  }) : _w = (rulesWindowSec * fs).toInt(),
       _s = pyRound(step * fs),
       _dedup = (beatDedupSec * fs).toInt() {
    if ((update ?? templateUpdate) || updaterState != null) {
      throw UnsupportedError(
        'the template update (config.TEMPLATE_UPDATE) is not ported to the '
        'app yet: it needs porting first',
      );
    }
    final given = template;
    if (given != null && given.fs != fs) {
      throw ArgumentError('template at ${given.fs} Hz, signal at $fs Hz');
    }
    if (fs != targetFs) {
      // detectQrs, the rate engine's detector, runs at targetFs only
      throw UnsupportedError('detectQrs runs at $targetFs Hz, not $fs');
    }
    final s = bm.sizes(fs);
    _pre = s.pre;
    _len = s.len;
    _lag = s.lag;
    if (template == null) _cal = [];
  }

  final int fs;
  final double step;

  /// The template: given, or learnt here (null until then).
  bm.Template? template;

  /// One map a step is appended (the class doc); null: nothing kept.
  final List<Map<String, Object?>>? trace;

  final int _w; // int(RULES_WINDOW_SEC * fs)
  final int _s; // int(round(step * fs))
  final int _dedup; // int(BEAT_DEDUP_SEC * fs)
  late final int _pre, _len, _lag; // beat_match.sizes(fs)

  // signal
  Float64List _buf = Float64List(0);
  int _buf0 = 0; // absolute sample index of _buf[0]
  int _n = 0; // samples received
  late int _nextEnd = _w;
  ({int end, List<int> peaks})? _pending; // the window not yet decided
  bool _firstWindow = true;

  // the beat stream (usable beats, absolute samples): its times, from
  // _tsT[_tsHead] (stream index _tsI0) on
  final List<double> _tsT = [];
  int _tsHead = 0;
  int _tsI0 = 0; // stream index of the first kept beat
  int _nStream = 0;
  int? _lastRaw; // last raw stream beat, for the duplicate check
  final Map<double, _Runs> _runs = {
    svtBpm: _Runs(svtBpm, true),
    fastBpm: _Runs(fastBpm - 1e-9, false),
  };

  // template learning: (time, beat window) while learning, null after
  List<({double t, Float64List w})>? _cal;
  int _calNext = 0; // next 10 s stretch to judge

  // decisions
  final ListQueue<({double t, bool ok, double bpm})> _hist = ListQueue();
  Map<int, double> _before = {}; // run over 150 start -> the rate before it
  final Map<int, (double, double)> _corr = {}; // sample -> (shape, size)
  double? _lastAlert;
  ListQueue<_ReportEntry> _report = ListQueue();
  double? _lastReport;

  int get _tsLength => _tsT.length - _tsHead;

  /// The first report still waiting to be decided: its t, in the tracker's
  /// time; null when none waits (L1: AiSignal keeps the rate windows from
  /// there on).
  double? get oldestPendingReport => _report.isEmpty ? null : _report.first.t;

  // ------------------------------------------------------------------ input

  /// Add samples; return the events they complete.
  List<FastNarrowEvent> push(List<double> samples) {
    final grown = Float64List(_buf.length + samples.length)
      ..setRange(0, _buf.length, _buf)
      ..setRange(_buf.length, _buf.length + samples.length, samples);
    _buf = grown;
    _n += samples.length;
    final out = <FastNarrowEvent>[];
    while (_n >= _nextEnd) {
      final end = _nextEnd;
      final win = Float64List.sublistView(_buf, end - _w - _buf0, end - _buf0);
      final (found, _) = detectQrs(win);
      final peaks = [for (final p in found) p + (end - _w)]..sort();
      final pending = _pending;
      if (pending != null) {
        out.addAll(_decide(pending.end, pending.peaks, _n));
      }
      _pending = (end: end, peaks: peaks);
      _nextEnd += _s;
      final keep =
          _nextEnd - _w - 2 * _s - fs; // what the next decision can need
      if (keep > _buf0) {
        _buf = Float64List.fromList(
          Float64List.sublistView(_buf, keep - _buf0),
        );
        _buf0 = keep;
      }
    }
    return out;
  }

  /// The wear is over: decide the last window, close every report run.
  List<FastNarrowEvent> finish() {
    final out = <FastNarrowEvent>[];
    final pending = _pending;
    if (pending != null) {
      out.addAll(_decide(pending.end, pending.peaks, _n));
      _pending = null;
    }
    _report = ListQueue.of([
      for (final r in _report)
        (t: r.t, state: r.state ?? false, s0: r.s0, info: r.info),
    ]);
    return out..addAll(_flushReport());
  }

  // ------------------------------------------------------------------ beats

  bool _usable(int p, int dataEnd) =>
      p - _pre - _lag >= 0 && p - _pre + _len + _lag <= dataEnd;

  /// The beat windows of [peaks] (absolute samples), from the buffer.
  List<Float64List> _ext(List<int> peaks) {
    final n = _len + 2 * _lag;
    return [
      for (final p in peaks)
        Float64List.fromList(
          Float64List.sublistView(_buf, p - _buf0 - _pre - _lag).sublist(0, n),
        ),
    ];
  }

  double _tsOf(int i) {
    final k = i - _tsI0;
    if (k < 0) {
      // never wrap round to the newest beats
      throw RangeError('stream beat $i is no longer kept (oldest $_tsI0)');
    }
    return _tsT[_tsHead + k];
  }

  /// Stream times of indices lo to hi - 1 (within what is kept).
  List<double> _times(int lo, int hi) {
    final a = (lo > _tsI0 ? lo : _tsI0) - _tsI0;
    final b = (hi > _tsI0 ? hi : _tsI0) - _tsI0;
    if (b > _tsLength) {
      throw RangeError('stream beat ${hi - 1} is not in the stream yet');
    }
    return [for (var k = a; k < b; k++) _tsT[_tsHead + k]];
  }

  List<FastNarrowEvent> _addStream(List<int> peaks, int dataEnd) {
    for (final p in peaks) {
      final last = _lastRaw;
      final dup = last != null && p - last <= _dedup;
      _lastRaw = p;
      if (dup || !_usable(p, dataEnd)) continue;
      final i = _nStream, t = p / fs;
      _nStream++;
      _tsT.add(t);
      var runI = double.nan;
      if (i >= runRr) {
        runI = npMedian(_diff(_times(i - runRr, i + 1)));
      }
      final runAt = runI;
      double drop() {
        final a = i - runRr - onsetBefore;
        if (a < 0) return double.nan;
        final rr = _diff(_times(a, i - runRr + 1));
        return 1.0 - runAt / npMedian(rr);
      }

      for (final r in _runs.values) {
        r.add(i, runI, drop);
      }
      _cal?.add((t: t, w: _ext([p])[0]));
      // the template update's beats (not ported; the header)
    }
    while (_tsLength > keepBeats && _tsT.last - _tsT[_tsHead] > keepSec) {
      _tsHead++;
      _tsI0++;
    }
    if (_tsHead > 4096) {
      _tsT.removeRange(0, _tsHead);
      _tsHead = 0;
    }
    return const [];
  }

  /// Judge every 10 s stretch the stream has finished; the first that
  /// qualifies is the template.
  List<FastNarrowEvent> _learn() {
    final cal = _cal;
    if (cal == null || cal.isEmpty) return const [];
    var c = cal;
    final tLast = c.last.t;
    while ((_calNext + 1) * bm.calSec <= tLast) {
      final m = _calNext;
      _calNext++;
      final t = [for (final e in c) e.t];
      final i = bisectLeft(t, m * bm.calSec);
      final j = bisectLeft(t, (m + 1) * bm.calSec);
      Float64List? w;
      double? bpm;
      if (j - i >= bm.calMinBeats && t[j - 1] > t[i]) {
        bpm = 60.0 * (j - i - 1) / (t[j - 1] - t[i]);
        if (bm.calBpm.lo <= bpm && bpm <= bm.calBpm.hi) {
          w = bm.dominantTemplate(
            [for (final e in c.sublist(i, j)) e.w],
            _len,
            _lag,
          );
        }
      }
      trace?.add({
        'stage': 'learn',
        'stretch': m,
        'beats': j - i,
        'bpm': bpm,
        'template': w != null,
      });
      if (w != null) {
        final tpl = bm.Template(
          waveform: w,
          fs: fs,
          start: m * bm.calSec,
          end: (m + 1) * bm.calSec,
        );
        template = tpl;
        _cal = null;
        // with the template update on, the updater would start here (not
        // ported; the header)
        return [
          FastNarrowEvent('template', tpl.end, {'template': tpl}),
        ];
      }
      c = c.sublist(j);
      _cal = c;
    }
    return const [];
  }

  /// (shape, size) of these beats against the template; NaN without one.
  ({List<double> shape, List<double> size}) _match(List<int> peaks) {
    final n = peaks.length;
    final tpl = template;
    if (tpl == null || n == 0) {
      return (
        shape: List.filled(n, double.nan),
        size: List.filled(n, double.nan),
      );
    }
    final fresh = [
      for (final p in peaks)
        if (!_corr.containsKey(p)) p,
    ];
    if (fresh.isNotEmpty) {
      final m = bm.match(_ext(fresh), tpl, fs);
      for (var k = 0; k < fresh.length; k++) {
        _corr[fresh[k]] = (m.shape[k], m.size[k]);
      }
      trace?.add({
        'stage': 'match',
        'beats': [
          for (var k = 0; k < fresh.length; k++)
            [fresh[k], m.shape[k], m.size[k]],
        ],
      });
    }
    final pairs = [for (final p in peaks) _corr[p]!];
    return (
      shape: [for (final q in pairs) q.$1],
      size: [for (final q in pairs) q.$2],
    );
  }

  // -------------------------------------------------------------- decisions

  List<FastNarrowEvent> _decide(int end, List<int> peaks, int dataEnd) {
    final out = <FastNarrowEvent>[];
    final fresh = _firstWindow
        ? peaks
        : [
            for (final p in peaks)
              if (p >= end - _s) p,
          ];
    _firstWindow = false;
    out.addAll(_addStream(fresh, dataEnd));
    out.addAll(_learn());
    out.addAll(_resolveEnds());

    final tEnd = end / fs;
    final from = end - (sustain * fs).toInt();
    final b = [
      for (final p in peaks)
        if (p >= from) p,
    ];
    final use = [
      for (final p in b)
        if (_usable(p, dataEnd)) p,
    ];
    const need = sustain - 60.0 / vtMinBpm;
    final ok =
        b.length >= 3 && (b.last - b.first) / fs >= need && use.length >= 3;
    var bpm = double.nan;
    if (ok) {
      final rr = [for (var k = 0; k + 1 < b.length; k++) (b[k + 1] - b[k]) / fs]
        ..sort();
      final m = trimmedMean(rr, rateRunTrim);
      bpm = m > 0 ? 60.0 / m : double.nan;
    }
    final r100 = _runs[svtBpm]!, r150 = _runs[fastBpm]!;
    final s100 = r100.newest(_tsOf, tEnd, _tsI0);
    final s150 = r150.newest(_tsOf, tEnd, _tsI0);
    if (s150 >= 0 && !_before.containsKey(s150)) {
      _before = {s150: _rateBefore(_tsOf(s150))};
    }
    _hist.add((t: tEnd, ok: ok, bpm: bpm));
    while (_hist.isNotEmpty && _hist.first.t < tEnd - keepSec) {
      _hist.removeFirst();
    }
    final forget = end - (2 * sustain * fs).toInt();
    _corr.removeWhere((p, _) => p < forget);
    if (!(ok && bpm >= fastBpm && b.length >= 4)) {
      trace?.add({
        'stage': 'decide',
        't': tEnd,
        'ok': ok,
        'bpm': bpm,
        'beats': b.length,
        'use': use.length,
        'fast': false,
      });
      return out..addAll(_flushReport());
    }

    final (:shape, :size) = _match(use);
    var alikeCount = 0;
    for (var k = 0; k < shape.length; k++) {
      if (bm.alike(shape[k], size[k])) alikeCount++;
    }
    final share = alikeCount / shape.length;
    final vtRunNow = longestRun([
      for (var k = 0; k < shape.length; k++) bm.unlike(shape[k], size[k]),
    ]);
    final tAll = _times(_tsI0, _nStream);
    final lzFrom = tEnd - lzSec;
    final lz = afScore(
      _diff([
        for (final t in tAll)
          if (t > lzFrom && t <= tEnd) t,
      ]),
    );
    var stabRun = double.nan;
    var org = false;
    if (s100 >= 0) {
      final lo30 = _tsI0 + bisectLeft(tAll, tEnd - sustain);
      final rr = _diff(_times(s100 > lo30 ? s100 : lo30, _nStream));
      if (rr.length >= 3) {
        stabRun = npMedian([for (final d in _diff(rr)) d.abs()]) * 1000.0;
      }
      org = organizedRr(rr);
    }
    final d150 = s150 >= 0 ? (r150.drop[s150] ?? double.nan) : double.nan;
    final d100 = s100 >= 0 ? (r100.drop[s100] ?? double.nan) : double.nan;
    final before = s150 >= 0 ? (_before[s150] ?? double.nan) : double.nan;
    final notAf = !(lz > lzAf);
    final regular = stabRun <= stabilityMs;
    final info = <String, Object?>{
      'bpm': bpm,
      'share': share,
      'vt_run': vtRunNow,
      'regular_ms': stabRun,
      'lorenz': lz,
      'organized': org,
      'start_drop': d100,
      'onset_drop': d150,
      'rate_before': before,
    };

    final alert =
        share >= shareMin &&
        regular &&
        (d150.isFinite && d150 >= onsetDrop) &&
        vtRunNow < vtRun &&
        notAf &&
        before < fastBpm;
    final base =
        share >= shareMin && ((regular && notAf) || org) && vtRunNow < vtRun;
    trace?.add({
      'stage': 'decide',
      't': tEnd,
      'ok': ok,
      'bpm': bpm,
      'beats': b.length,
      'use': use.length,
      'fast': true,
      'info': Map.of(info),
      'alert': alert,
      'base': base,
    });
    if (alert) {
      final last = _lastAlert;
      if (last == null || tEnd - last > sustain + step + 1e-6) {
        out.add(FastNarrowEvent('alert', tEnd, info));
      }
      _lastAlert = tEnd;
    }

    if (base) {
      if (d100.isFinite && d100 >= onsetDrop) {
        _report.add((t: tEnd, state: true, s0: s100, info: info));
      } else if (s100 >= 0) {
        _report.add((t: tEnd, state: null, s0: s100, info: info));
      }
    }
    return out..addAll(_flushReport());
  }

  /// The app's 30 s rate at the last decision that ended at or before t0.
  double _rateBefore(double t0) {
    for (final h in _hist.toList().reversed) {
      if (h.t <= t0) return h.ok ? h.bpm : double.nan;
    }
    return double.nan;
  }

  /// Report entries waiting on a run over 100 that has now ended with
  /// [onsetBefore] intervals after it: abrupt end or not.
  List<FastNarrowEvent> _resolveEnds() {
    final r = _runs[svtBpm]!;
    final done = <int, bool>{};
    for (final e in r.ended.entries.toList()) {
      final s0 = e.key, j1 = e.value;
      if (_nStream >= j1 + onsetBefore + 1 || j1 < runRr) {
        var rise = double.nan;
        if (j1 >= runRr && j1 - runRr >= _tsI0) {
          final rr = _diff(_times(j1 - runRr, j1 + onsetBefore + 1));
          rise =
              1.0 -
              npMedian(rr.sublist(0, runRr)) / npMedian(rr.sublist(runRr));
        }
        done[s0] = rise.isFinite && rise >= onsetDrop;
        r.ended.remove(s0);
        trace?.add({
          'stage': 'end',
          'start': s0,
          'last': j1,
          'rise': rise,
          'abrupt': done[s0],
        });
      }
    }
    if (done.isNotEmpty) {
      _report = ListQueue.of([
        for (final q in _report)
          (
            t: q.t,
            state: q.state == null && done.containsKey(q.s0)
                ? done[q.s0]
                : q.state,
            s0: q.s0,
            info: q.info,
          ),
      ]);
    }
    r.drop.removeWhere((s, _) => s < r.lastFastS0 && !r.ended.containsKey(s));
    final r150 = _runs[fastBpm]!;
    r150.drop.removeWhere((s, _) => s < r150.lastFastS0);
    return const [];
  }

  /// Report entries from the decided front of the queue, grouped into
  /// episodes as the alert is (a new one after more than 30 s without).
  List<FastNarrowEvent> _flushReport() {
    final out = <FastNarrowEvent>[];
    while (_report.isNotEmpty && _report.first.state != null) {
      final q = _report.removeFirst();
      if (!q.state!) continue;
      final last = _lastReport;
      if (last == null || q.t - last > sustain + step + 1e-6) {
        out.add(FastNarrowEvent('report', q.t, q.info));
      }
      _lastReport = q.t;
    }
    return out;
  }
}
