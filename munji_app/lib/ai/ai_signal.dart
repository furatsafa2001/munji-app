import 'dart:math' as math;
import 'dart:typed_data';

import '../services/device_config.dart';
import 'ai_timeline.dart';
import 'beat_match.dart' as bm show Template;
import 'beat_track.dart';
import 'beat_windows.dart';
import 'decision_layer.dart';
import 'fast_narrow.dart';
import 'gate_frames.dart';
import 'p_wave.dart';
import 'packet_stream.dart' hide pyRound;
import 'patch_on.dart';
import 'rate_engine.dart' show analyse;
import 'rate_rules.dart' show BeatUpdate, RateReport, pyRound;
import 'stream_filter.dart';
import 'template_comparator.dart' show TemplateComparator;
import 'wide_baseline.dart' show WideBaseline;

/// The models the signal side runs, as functions, so that this class does
/// not load them (no rootBundle here): the app passes the loaded models'
/// run methods, a test what it likes.
///
/// - gate: one normalised 5 s block (float32 [1250]) -> P(usable).
/// - beat: one normalised 20 s window (float32 [5000]) -> the beat model's
///   output (float32 [5000 x 4]).
/// - shockable: one normalised 5 s window (float32 [1250]) -> P(shockable).
/// - rhythm: one normalised 30 s window (float32 [7500]) -> P(NSR, AF,
///   OTHER).
/// - pVt: the VF/VT namer on one window's float64 z
///   (GateFramer.normalize64) -> P(VT).
/// - wide: the wide baseline on the patient's wide template at patch-on
///   (WideBaseline.prep, float32 [201]) -> P(wide).
/// - comparator: the template comparator on one beat and the patient's wide
///   template (TemplateComparator.pairInputs, float32 [2 x 201]) ->
///   P(ventricular).
typedef AiModels = ({
  double Function(Float32List frame) gate,
  Float32List Function(Float32List window) beat,
  double Function(Float32List window) shockable,
  Float32List Function(Float32List window) rhythm,
  double Function(Float64List z) pVt,
  double Function(Float32List template) wide,
  double Function(Float32List pair) comparator,
});

/// One 5 s gate block from [start]: P(usable), or null when the block has a
/// sample missing (no model run).
typedef GateRow = ({int start, double? p});

/// One beat window [start, end), t = end / 250 s. [beats] are
/// (sample, class) on the timeline; [margin] is the beat model's smallest
/// argmax margin, there only when the model ran; [noData] the cause when a
/// sample is missing (no model run, usable false).
typedef BeatRow = ({
  double t,
  int start,
  int end,
  bool usable,
  List<(int, String)> beats,
  double? mean,
  double? margin,
  GapCause? noData,
});

/// One ShockableNet window [start, end): [p] P(shockable) and [pVt] the
/// namer's P(VT) where p reaches DecisionConfig.shockThreshold; both null
/// when a sample is missing ([noData]).
typedef ShockRow = ({
  double t,
  int start,
  int end,
  double? p,
  double? pVt,
  bool usable,
  bool? leadOff,
  double? mean,
  GapCause? noData,
});

/// One RhythmNet window [start, end): [p] P(NSR, AF, OTHER), null when a
/// sample is missing ([noData]).
typedef RhythmRow = ({
  double t,
  int start,
  int end,
  Float32List? p,
  bool usable,
  bool? leadOff,
  double? mean,
  GapCause? noData,
});

/// One rate window [start, end): [report] the rate engine's on it, null
/// when a sample is missing ([noData]); [pWave] whether the patient's P wave
/// was set at that tick (app_reference.py: self.p_wave is not None).
typedef RateRow = ({
  double t,
  int start,
  int end,
  bool usable,
  bool? leadOff,
  double? mean,
  RateReport? report,
  bool pWave,
  GapCause? noData,
});

/// One beat of a comparator row: the peak (a sample of the wear),
/// P(ventricular), unlike (TemplateComparator.isUnlike) and plausible (the
/// size check, TemplateComparator.plausible).
typedef ComparatorBeat = ({int peak, double p, bool unlike, bool plausible});

/// One comparator row (app_reference.py's comparator trace), for the beat
/// window [start, end): its beats in the peak stream's order; none, and
/// why ([noData]), when the window has a sample missing.
typedef ComparatorRow = ({
  double t,
  int start,
  int end,
  List<ComparatorBeat> beats,
  GapCause? noData,
});

/// One "alert" or "report" event of the SVT tracker (app_reference.py's
/// fast_narrow trace, and what on_fast_narrow gets): its time on the
/// timeline (seconds), its kind, the gate's verdict and the lead status of
/// the rate window ending then, and the event itself with its t moved to
/// the timeline (for the calls stage).
typedef FastNarrowRow = ({
  double t,
  String kind,
  bool usable,
  bool? leadOff,
  FastNarrowEvent event,
});

/// One SVT tracker AiSignal made, in order: its first sample on the
/// timeline, whether it was given the template, and its trace
/// (FastNarrowTracker's, times from [start]) when AiSignal was made with
/// traceFastNarrow, else null.
typedef FastNarrowRun = ({
  int start,
  bool given,
  List<Map<String, Object?>>? trace,
});

/// What AiSignal hands on for the decision layer (8-5), each as soon as it
/// is made, in app_reference.py's order, with [at]: the app's time (s) when
/// it could have it (_at for a tick; the app's time for a stop; the end of
/// the wear for finish). AiCalls (ai_calls.dart) makes the reference's calls
/// from it.
abstract interface class AiCallSink {
  /// _patch_on's calls (on_patch_template, set_baseline): patch-on found
  /// the patient's template at the tick ending at [t]; [record] has the QRS
  /// size, P(wide) and the wide verdict.
  void patchOn(double t, double at, PatchOnSearch record);

  /// _beat_window and _beat_window_no_data's calls (on_beats,
  /// on_template_beats, on_beat_check): the window's [row]; its
  /// [comparator] row, when one was made (once tplWide exists); the beat
  /// check's [update]; [leadOff] the lead status of the window
  /// (_lead_off(s, E)), which on_template_beats takes.
  void beatWindow(
    double at,
    BeatRow row,
    ComparatorRow? comparator,
    BeatUpdate update,
    bool? leadOff,
  );

  /// _shockable's call (on_shockable): the window's [row] and the tick's
  /// rate [report] (null when none, as rep).
  void shockable(double at, ShockRow row, RateReport? report);

  /// _rate and _rate_no_data's call (on_rate).
  void rate(double at, RateRow row);

  /// _fast_narrow_events' call (on_fast_narrow): one alert or report event
  /// of the SVT tracker.
  void fastNarrow(double at, FastNarrowRow row);

  /// _rhythm's call (on_rhythm).
  void rhythm(double at, RhythmRow row);

  /// _take_recordings at the end of _tick and of stop.
  void takeRecordings(double at);

  /// The end of finish: on_beat_check with the beat check's [flush] and
  /// flush, at [t] (the filtered signal's end, n / FS), then
  /// _take_recordings.
  void end(double t, double at, BeatUpdate flush);
}

/// The signal side of munji-ai's reference on the AI path's timeline:
/// munji_ai/inference/app_reference.py AppReference (push, stop, missing,
/// _resume, finish, _run_ticks, _at, _tick, _gate_blocks, _usable,
/// _lead_off, _no_data, _patch_on, _beat_window, _beat_window_no_data,
/// _comparator, _shockable, _rate, _rate_no_data, _fast_narrow_events,
/// _rhythm, _trim), section "Gaps and new measurements". It listens to its
/// [timeline] and works as the samples come.
///
/// - The filter: the samples go through a [StreamFilter] as they come. When
///   they stop, it is flushed (its last samples are final then); missing
///   samples go into the filtered signal as NaN, in their place; when the
///   samples come back, a new filter starts, in the same measurement as in
///   a new one.
/// - Ticks every 625 samples of the filtered signal (each window ends on
///   this 2.5 s grid). The grid goes on over a gap and over a new
///   measurement: a new session starts from a new AiSignal.
/// - Each tick, in order: the gate's new 5 s blocks, the patch-on search,
///   the beat window (20 s every 10 s, with the comparator), the rate
///   engine's report (40 s, every tick), ShockableNet (5 s every 2.5 s),
///   the rate row, the SVT tracker, RhythmNet (30 s every 15 s); the report
///   comes before ShockableNet as the reference hands it on with it. A
///   block or window with a sample missing runs no model and no rate
///   engine: its row says why ([GapCause]: patch first, then bluetooth,
///   then intended).
/// - Patch-on (7-4, _patch_on): [patchOn], a [PatchOnSearch] at each tick
///   on the filtered signal of the measurement so far, until it finds the
///   patient's template. Then [pWave] and [tplWide] are set, and the record
///   has the QRS size and the wide baseline's P(wide) ([AiModels] wide).
///   After a gap in the same measurement a search not over starts again
///   after it; a new measurement keeps the record in [patchOns], starts a
///   new search and sets [pWave] and [tplWide] back to null, as _resume.
/// - The rate engine (7-6c): [analyse] on each 40 s window with every
///   sample, with [pWave]; its [rateRows]. The rate row of the tick where
///   patch-on found the P wave has it already.
/// - The comparator (7-5, _comparator): the rate engine's beats make one
///   stream (_rate): the first rate window, of the wear or after a gap,
///   hands on all its beats, each later one those of its newest 2.5 s; a
///   beat within [dedup] samples of the one before is dropped, the one
///   before being the last one handed on, dropped or not. A rate window
///   with a sample missing hands on nothing. Each beat window, once
///   [tplWide] exists, runs the comparator ([AiModels] comparator) on the
///   stream's beats in the window whose cut ([cutBefore] samples before the
///   peak, [cutAfter] from it) is in the signal so far with every sample,
///   whether the gate passed the window or not: [comparatorRows], each beat
///   with P(ventricular), unlike and plausible. A beat run in an earlier
///   window keeps its answer. A beat window with a sample missing has a row
///   with no beats and the cause. The beat window comes before the rate
///   row, so it reads the beats of the rate windows up to the tick before.
///   After a gap, in the same measurement or a new one, the stream starts
///   again (_resume); after each tick the beats no later beat window can
///   need are forgotten (_trim).
/// - The beat check (7-6c): one [BeatTrack] for the whole wear (a gap or a
///   new measurement does not restart it, as the reference): each beat
///   window adds its beats ([beatChecks]), every class; a window with a
///   sample missing is not analysed. finish() adds its flush. placeAndFloor
///   reads x from [BeatTrack.keepFrom] (L1), not from the start of the wear
///   as the reference does: every beat it places is at least its pad (3 s)
///   after that, and it reads no further back, so the beats are the same.
/// - usable and mean: [BeatPost.judge] on the gate's blocks the window
///   reads, at the stage's line (morphology for the beat window, rhythm for
///   ShockableNet and RhythmNet). A block with a sample missing gives a
///   mean that is not a number: null here, and not usable.
/// - lead_off: of the samples of the window that came, true when one was
///   taken with a lead off, false when all were taken with the leads on,
///   null otherwise (none came, or the lead was not reported).
/// - The SVT tracker (7-7b, fast_narrow.dart FastNarrowTracker): one at a
///   time, pushed the filtered samples from where it started up to each
///   tick, after the rate row (while the samples have not stopped). When
///   the samples stop, it gets the rest and finishes; when they come back,
///   a new one starts at the first tick at or after them, given the old
///   one's template in the same measurement, none in a new one (the
///   template update is off, config.TEMPLATE_UPDATE). finish() gives it
///   the rest and finishes it unless the samples had stopped (7-7b.0: a
///   wear that ends in a gap gives it nothing more). Its events, their
///   times moved to the timeline (_fast_narrow_events): a "template" event
///   sets the measurement's [PatchOnSearch.trackerTemplate] and goes
///   nowhere else; each "alert" and "report" event is a [fastNarrowRows]
///   row with the gate's verdict and the lead status of the rate window
///   ending at its time. [fastNarrowRuns]: each tracker made, with its trace
///   when asked for (traceFastNarrow).
/// - No model ever gets a value that is not a number (G6 in munji-ai), nor
///   the SVT tracker: a StateError if one would.
/// - The timeline's mark_lead_off check: samples a tick has read already
///   cannot be marked (a StateError), as app_reference.py.
/// - The decision layer's calls (8-5, _at, _call, _take_recordings): with
///   [calls], each row the decision layer reads is handed on as soon as it
///   is made, in the reference's order, with the app's time of it. Each
///   tick: patch-on found, the beat window (its row, its comparator row,
///   the beat check's update and its lead status), ShockableNet with the
///   tick's rate report, the rate row, each SVT tracker row, RhythmNet,
///   then the recording requests. A tick's time is _at: the app's time when
///   the filter let the window's last sample be final (its 125-sample
///   block's end plus the look-ahead), or when it counted it missing. A
///   stop hands on the tracker's last rows and the recording requests at
///   the app's time; finish hands on the tracker's last rows (unless the
///   samples had stopped) and the end (the beat check's flush) at the end
///   of the wear. With no [calls], nothing is handed on and the rows are
///   the same.
/// - Trimming (L1, the app's own: munji-ai keeps the whole wear). With
///   [keepSignalSec] null (the default) nothing is trimmed: every row, call
///   and record is as before. With a number, after each tick the filtered
///   signal, the timeline's samples and the gate's blocks before the
///   oldest sample a part can still read are forgotten: the gate's next
///   block, the next beat window less the comparator's cut ([cutBefore]),
///   the beat check's [BeatTrack.keepFrom], the next rate, ShockableNet and
///   RhythmNet windows, the SVT tracker's next sample (while one runs),
///   patch-on's next search (while it searches, unless a gap overlaps it:
///   it can run only once [PatchOnSearch.resumeAt] moves it past the gap,
///   and it is remembered as blocked, L1.1),
///   and never the last keepSignalSec seconds. Samples keep their numbers:
///   [filtered] is the kept part, from [filteredFirst], and a part that
///   would read a sample forgotten throws a StateError naming it and the
///   part, never reads a wrong value. The rate windows the SVT tracker's
///   rows read are kept for fast_narrow.dart's keepSec before the tick, and
///   further back while it has a report waiting. The comparator's beats are
///   trimmed in every case (_trim). [keepRows] false keeps no row lists
///   ([calls] still gets everything). The calls, alerts, recordings and
///   report are the same as with nothing trimmed, bit for bit.
///
/// Not here: the decision layer (AiCalls, ai_calls.dart, makes its calls
/// from [calls]); the app's clock (it waits for the engineer's test, stage
/// 2b).
class AiSignal implements TimelineListener {
  /// [traceFastNarrow]: give each SVT tracker a trace ([fastNarrowRuns]).
  /// [calls]: where the decision layer's inputs go (8-5); none, and nothing
  /// is handed on. [keepSignalSec]: null, nothing is trimmed (as the
  /// reference); a number of seconds, 0 or more, trim after each tick
  /// keeping at least that much (0: only what the parts need); not a
  /// finite number or less than 0: an ArgumentError. [keepRows] false: the
  /// row lists stay empty.
  AiSignal(
    this.models, {
    this.traceFastNarrow = false,
    this.calls,
    this.keepSignalSec,
    this.keepRows = true,
  }) {
    final keep = keepSignalSec;
    if (keep != null && !(keep.isFinite && keep >= 0)) {
      throw ArgumentError.value(
        keep,
        'keepSignalSec',
        'a number of seconds, 0 or more',
      );
    }
    _newTracker(0, null);
  }

  /// What the app's service keeps (L1): 3 minutes, the project owner's
  /// decision, 19 December 2026; three times munji-ai's
  /// config.ECG_KEEP_MIN_SEC (60 s: the farthest a saved strip starts
  /// before its request; 51.5 s in the version 2 golden, cinc/f450s
  /// profound_bradycardia).
  static const double liveKeepSec = 180.0;

  /// The signal kept at least, in seconds; null: the whole wear (L1).
  final double? keepSignalSec;

  /// false: [gateRows], [beatRows], [shockRows], [rhythmRows], [rateRows],
  /// [comparatorRows], [fastNarrowRows], [beatChecks] and [fastNarrowRuns]
  /// stay empty (L1).
  final bool keepRows;

  final AiModels models;

  /// Each SVT tracker gets a trace (FastNarrowTracker's trace).
  final bool traceFastNarrow;

  /// Where the decision layer's inputs go, each with its time (8-5).
  final AiCallSink? calls;

  /// The Bluetooth timeline this signal side listens to.
  late final AiTimeline timeline = AiTimeline(listener: this);

  /// The sample rate: config.TARGET_FS.
  static const int fs = DeviceConfig.sampleRateHz;

  /// TICK in app_reference.py: every window ends on this grid.
  static const int tick = 625;

  /// QLEN: the gate's 5 s blocks.
  static const int gateSamples = GateFramer.blockSamples;

  /// BEAT_LEN and BEAT_STRIDE.
  static const int beatSamples = 5000, beatStride = 2500;

  /// SHOCK_LEN and SHOCK_STRIDE.
  static const int shockSamples = 1250, shockStride = 625;

  /// RHYTHM_LEN and RHYTHM_STRIDE.
  static const int rhythmSamples = 7500, rhythmStride = 3750;

  /// RATE_LEN: int(round(config.RULES_WINDOW_SEC x fs)), a rate window every
  /// tick.
  static const int rateSamples = 10000;

  /// CUT_BEFORE and CUT_AFTER: the comparator's cut around a peak,
  /// TemplateComparator.beatSamples (221) with the peak at pre + lag: 85
  /// samples before it, the peak and 135 after.
  static const int cutBefore = TemplateComparator.pre + TemplateComparator.lag;
  static const int cutAfter =
      TemplateComparator.window -
      TemplateComparator.pre +
      TemplateComparator.lag;

  /// DEDUP: int(config.BEAT_DEDUP_SEC x fs), 37 samples.
  static final int dedup = (beatDedupSec * fs).toInt();

  StreamFilter _filter = StreamFilter();
  Float64List _x = Float64List(1 << 16);
  int _xBase = 0; // the sample in _x[0]
  int _first = 0; // the oldest sample kept (the timeline's first too)
  int _xn = 0;
  int _nextTick = tick;
  bool _finished = false;
  final List<double> _p5 = [];
  int _p5First = 0; // the gate block in _p5[0]

  final List<GateRow> gateRows = [];
  final List<BeatRow> beatRows = [];
  final List<ShockRow> shockRows = [];
  final List<RhythmRow> rhythmRows = [];
  final List<RateRow> rateRows = [];
  final List<ComparatorRow> comparatorRows = [];

  /// The SVT tracker's alert and report events, in order.
  final List<FastNarrowRow> fastNarrowRows = [];

  /// Each SVT tracker made, in order.
  final List<FastNarrowRun> fastNarrowRuns = [];

  /// The beat check's updates: one for each beat window, then finish()'s
  /// flush.
  final List<BeatUpdate> beatChecks = [];

  /// The patient's P wave for the rate engine: set by patch-on (7-4) when it
  /// learns it, null until then; a new measurement sets it back to null.
  PWave? pWave;

  /// The patch-on search of this measurement, and its record.
  PatchOnSearch patchOn = PatchOnSearch();

  /// The records of the measurements before this one, in order
  /// (app_reference.py patch_ons).
  final List<PatchOnSearch> patchOns = [];

  /// The patient's wide template from patch-on (201 samples, R at 75; for
  /// the comparator, 7-5), null until then; a new measurement sets it back
  /// to null.
  Float64List? tplWide;

  /// Made once with the AiSignal, never started again.
  final BeatTrack _track = BeatTrack();

  // the detector's beats for the comparator (_stream, _last_peak,
  // _first_rate, _cmp): started again after a gap
  final List<int> _stream = [];
  int? _lastPeak;
  bool _firstRate = true;
  final Map<int, (double, bool)> _cmp = {};

  // the SVT tracker (_tracker, _fn_start, _fn_pushed) and each rate
  // window's (usable, lead_off) by its end (_rate_win)
  late FastNarrowTracker _tracker;
  int _fnStart = 0;
  int _fnPushed = 0;
  bool _trackerOn = false; // from _newTracker to _endTracker

  /// The start of a patch-on search a gap overlaps (L1.1); null when none
  /// is known. See [_searchMissing].
  int? _blockedSearch;
  final Map<int, (bool, bool?)> _rateWin = {};

  /// The filtered signal kept, final samples only, NaN where missing: index
  /// i is sample [filteredFirst] + i (with nothing trimmed, the whole of it
  /// from sample 0). A view: read only.
  Float64List get filtered =>
      Float64List.sublistView(_x, _first - _xBase, _xn - _xBase);

  /// The oldest sample of the filtered signal kept (L1); 0 until trimmed.
  int get filteredFirst => _first;

  /// The filtered samples kept (L1).
  int get heldSamples => _xn - _first;

  /// The filtered signal's array length in samples (L1).
  int get capacity => _x.length;

  /// The first tick not run yet (in samples).
  int get nextTick => _nextTick;

  /// The end of the wear: the filter's last samples and the windows they
  /// end. Samples after it are refused.
  void finish() {
    if (_finished) return;
    if (!timeline.stopped) _append(_filter.flush());
    _runTicks();
    final at = math.max(timeline.now, timeline.samples) / fs;
    // stopped: the tracker ended at the gap (samplesStopped), none came since
    if (!timeline.stopped) _endTracker(at);
    final k = _track.keepFrom;
    final flush = _track.flush(_window(k, _xn, 'the beat check'), xStart: k);
    if (keepRows) beatChecks.add(flush);
    calls?.end(_xn / fs, at, flush);
    _finished = true;
  }

  // ------------------------------------------------------------ the timeline
  @override
  void samplesCame(Float64List mv) {
    if (_finished) {
      throw StateError('this wear is over (finish was called)');
    }
    _append(_filter.push(mv));
    _runTicks();
  }

  @override
  void samplesStopped() {
    _append(_filter.flush());
    _runTicks(); // timeline.stopped is true already: they push nothing
    final at = timeline.now / fs; // the timeline has the stop's now already
    _endTracker(at);
    calls?.takeRecordings(at);
  }

  @override
  void samplesMissing(int n) {
    _grow(_xn + n);
    _x.fillRange(_xn - _xBase, _xn - _xBase + n, double.nan);
    _xn += n;
    _runTicks();
  }

  @override
  void samplesResumed(bool newMeasurement) {
    _filter = StreamFilter();
    final start = timeline.samples; // the timeline adds the measurement after
    // a new SVT tracker from the first tick at or after start (Python's
    // -(-start // TICK) * TICK), given the old one's template in the same
    // measurement; the updater_state branch is not here (the template
    // update is off, config.TEMPLATE_UPDATE)
    _newTracker(
      (start + tick - 1) ~/ tick * tick,
      newMeasurement ? null : _tracker.template,
    );
    _stream.clear();
    _lastPeak = null;
    _firstRate = true;
    _cmp.clear();
    // resumeAt or a new measurement moves the search's start (L1.1)
    _blockedSearch = null;
    if (newMeasurement) {
      patchOns.add(patchOn);
      patchOn = PatchOnSearch(
        measurement: timeline.measurements.length,
        from: start,
      );
      pWave = null;
      tplWide = null;
    } else {
      patchOn.resumeAt(start);
    }
  }

  @override
  void checkLeadOff(int first) {
    if (first < _nextTick - tick) {
      throw StateError(
        'those samples were read already: mark them before 4 s have passed',
      );
    }
  }

  void _append(Float64List y) {
    if (y.isEmpty) return;
    _grow(_xn + y.length);
    _x.setRange(_xn - _xBase, _xn - _xBase + y.length, y);
    _xn += y.length;
  }

  /// Room up to sample [need], as the timeline's arrays: the kept part
  /// moves to the start first, and _x grows only if it still does not fit.
  void _grow(int need) {
    if (need - _xBase <= _x.length) return;
    final kept = _xn - _first;
    if (_first > _xBase) {
      _x.setRange(0, kept, _x, _first - _xBase);
      _xBase = _first;
      if (need - _xBase <= _x.length) return;
    }
    _x = Float64List(math.max(need - _xBase, 2 * _x.length))
      ..setRange(0, kept, _x);
  }

  // ------------------------------------------------------------ ticks
  void _runTicks() {
    while (_nextTick <= _xn) {
      _tick(_nextTick);
      _nextTick += tick;
    }
  }

  void _tick(int e) {
    final at = _at(e);
    _gateBlocks(e);
    _patchOn(e, at);
    if (e >= beatSamples && (e - beatSamples) % beatStride == 0) {
      _beatWindow(e - beatSamples, e, at);
    }
    const rate = 'the rate engine';
    final rateGap = e >= rateSamples ? _noData(e - rateSamples, e, rate) : null;
    final report = e >= rateSamples && rateGap == null
        ? analyse(_window(e - rateSamples, e, rate), pWave: pWave)
        : null;
    if (e >= shockSamples && (e - shockSamples) % shockStride == 0) {
      _shockable(e - shockSamples, e, report, at);
    }
    if (e >= rateSamples) {
      _rate(e - rateSamples, e, report, rateGap, at);
    }
    if (!timeline.stopped && e > _fnPushed) {
      _fastNarrowEvents(_pushTracker(e), at);
    }
    if (e >= rhythmSamples && (e - rhythmSamples) % rhythmStride == 0) {
      _rhythm(e - rhythmSamples, e, at);
    }
    calls?.takeRecordings(at);
    _trim(e);
    _trimWear(e);
  }

  /// _at: the app's time (s) when the raw signal let sample [e] - 1 be
  /// final: its block's end plus the filter's look-ahead, or the app's time
  /// when that is later than it (the filter's last blocks, flushed); a
  /// missing sample is known when it is counted (the app's time).
  double _at(int e) {
    _check(e - 1, 'the tick\'s time');
    if (timeline.flagAt(e - 1) >= 2) return timeline.now / fs;
    const block = StreamFilter.blockSamples;
    final blockEnd = ((e - 1) ~/ block + 1) * block;
    return math.min(blockEnd + StreamFilter.lookaheadSamples, timeline.now) /
        fs;
  }

  void _gateBlocks(int e) {
    const part = 'the gate';
    final k = e ~/ gateSamples;
    for (var b = _p5First + _p5.length; b < k; b++) {
      final s = b * gateSamples;
      double? p;
      if (_noData(s, s + gateSamples, part) == null) {
        p = models.gate(_input(_window(s, s + gateSamples, part), 'gate'));
      }
      _p5.add(p ?? double.nan);
      if (keepRows) gateRows.add((start: s, p: p));
    }
  }

  /// _patch_on: the search, and its calls once it finds the template. A
  /// sample of a search is missing where a gap overlaps it: the timeline's
  /// gaps answer it (a flag of 2 or more is set only in a gap), not the
  /// flags, so it reads nothing patch-on no longer needs ([_searchMissing]).
  void _patchOn(int e, double at) {
    final found = patchOn.tick(
      e,
      filtered,
      _searchMissing,
      (w) => models.wide(_input64(w, 'the wide baseline')),
      xStart: _first,
    );
    if (found == null) return;
    tplWide = found.wide;
    pWave = found.pWave;
    calls?.patchOn(e / fs, at, patchOn);
  }

  /// Whether a sample of patch-on's search [s, e) is missing: a gap
  /// overlaps it (L1.1). Asked by patch-on's search (_patchOn) and by
  /// _trimWear. Once a gap overlaps a search, its start is remembered
  /// ([_blockedSearch]) and the timeline is not asked about it again,
  /// until samplesResumed forgets it. This is sound:
  ///
  /// - a missing sample's flag never changes back, so a span with a gap
  ///   keeps it;
  /// - while blocked, the search's start and span do not change: its start
  ///   moves only by resumeAt or a new measurement (samplesResumed), and
  ///   its span grows only when a search runs (PatchOnSearch's _tile);
  /// - the first time a search is found blocked, its start is still kept:
  ///   an open search keeps its start ([_trimWear]) until then, so
  ///   [AiTimeline.anyGap] can answer.
  ///
  /// Without it, trimming past a blocked search's start can drop the gap
  /// that blocks it (a gap whose cause changed is a second entry), and
  /// anyGap, asked again, could not tell: its StateError.
  bool _searchMissing(int s, int e) {
    if (s == _blockedSearch) return true;
    final gap = timeline.anyGap(s, e);
    if (gap) _blockedSearch = s;
    return gap;
  }

  void _beatWindow(int s, int e, double at) {
    const part = 'the beat window';
    final gap = _noData(s, e, part);
    final judged = _judge(s, e, part);
    final mean = _orNull(judged.mean);
    // the beat check reads from its keepFrom on (L1): the same beats
    final k = _track.keepFrom;
    if (gap != null) {
      final BeatRow row = (
        t: e / fs,
        start: s,
        end: e,
        usable: false,
        beats: const [],
        mean: mean,
        margin: null,
        noData: gap,
      );
      if (keepRows) beatRows.add(row);
      ComparatorRow? cmp;
      if (tplWide != null) {
        cmp = (t: e / fs, start: s, end: e, beats: const [], noData: gap);
        if (keepRows) comparatorRows.add(cmp);
      }
      final update = _track.addWindow(
        _window(k, e, 'the beat check'),
        s,
        false,
        const [],
        xStart: k,
      );
      if (keepRows) beatChecks.add(update);
      calls?.beatWindow(at, row, cmp, update, _leadOff(s, e, part));
      return;
    }
    var beats = <(int, String)>[];
    double? margin;
    if (judged.usable) {
      final probs = models.beat(_input(_window(s, e, part), 'beat'));
      beats = [
        for (final ev in BeatPost.events(
          BeatPost.cleanMask(BeatPost.argmax(probs)),
        ))
          (s + ev.centre, ev.name),
      ];
      margin = BeatPost.margin(probs);
    }
    final BeatRow row = (
      t: e / fs,
      start: s,
      end: e,
      usable: judged.usable,
      beats: beats,
      mean: mean,
      margin: margin,
      noData: null,
    );
    if (keepRows) beatRows.add(row);
    final cmp = tplWide != null ? _comparator(s, e) : null;
    final update = _track.addWindow(
      _window(k, e, 'the beat check'),
      s,
      judged.usable,
      [for (final b in beats) b.$1],
      xStart: k,
    );
    if (keepRows) beatChecks.add(update);
    calls?.beatWindow(at, row, cmp, update, _leadOff(s, e, part));
  }

  /// _shockable: [report] the tick's rate report, handed on with it.
  void _shockable(int s, int e, RateReport? report, double at) {
    const part = 'ShockableNet';
    final gap = _noData(s, e, part);
    final lead = _leadOff(s, e, part);
    final judged = _judge(s, e, part, line: BeatPost.rhythmLine);
    final mean = _orNull(judged.mean);
    if (gap != null) {
      final ShockRow row = (
        t: e / fs,
        start: s,
        end: e,
        p: null,
        pVt: null,
        usable: false,
        leadOff: lead,
        mean: mean,
        noData: gap,
      );
      if (keepRows) shockRows.add(row);
      calls?.shockable(at, row, report);
      return;
    }
    final x = _window(s, e, part);
    final p = models.shockable(_input(x, 'shockable'));
    double? pVt;
    if (p >= const DecisionConfig().shockThreshold) {
      final z = GateFramer.normalize64(x);
      _finite(z, 'the namer');
      pVt = models.pVt(z);
    }
    final ShockRow row = (
      t: e / fs,
      start: s,
      end: e,
      p: p,
      pVt: pVt,
      usable: judged.usable,
      leadOff: lead,
      mean: mean,
      noData: null,
    );
    if (keepRows) shockRows.add(row);
    calls?.shockable(at, row, report);
  }

  /// _rate and _rate_no_data: [report] made by _tick, null when [gap].
  void _rate(int s, int e, RateReport? report, GapCause? gap, double at) {
    const part = 'the rate engine';
    final judged = _judge(s, e, part, line: BeatPost.rhythmLine);
    final usable = gap == null && judged.usable;
    final lead = _leadOff(s, e, part);
    _rateWin[e] = (usable, lead);
    final RateRow row = (
      t: e / fs,
      start: s,
      end: e,
      usable: usable,
      leadOff: lead,
      mean: _orNull(judged.mean),
      report: report,
      pWave: pWave != null,
      noData: gap,
    );
    if (keepRows) rateRows.add(row);
    if (report != null) _addPeaks(s, e, report.peaks);
    calls?.rate(at, row);
  }

  // ------------------------------------------------------- the SVT tracker
  /// A new SVT tracker from [start] (a tick), given [template] or none.
  void _newTracker(int start, bm.Template? template) {
    final trace = traceFastNarrow ? <Map<String, Object?>>[] : null;
    _tracker = FastNarrowTracker(
      fs: fs,
      step: rulesStrideSec,
      template: template,
      trace: trace,
    );
    _fnStart = _fnPushed = start;
    _trackerOn = true;
    if (keepRows) {
      fastNarrowRuns.add((start: start, given: template != null, trace: trace));
    }
  }

  /// The tracker gets x[_fnPushed:to] (none when to is not past it, as
  /// Python's slice), checked finite (G6); its events.
  List<FastNarrowEvent> _pushTracker(int to) {
    final events = <FastNarrowEvent>[];
    if (to > _fnPushed) {
      const name = 'the SVT tracker';
      final part = _window(_fnPushed, to, name);
      _finite(part, name);
      events.addAll(_tracker.push(part));
    }
    _fnPushed = to;
    return events;
  }

  /// stop and finish: the tracker gets the rest of the filtered signal and
  /// finishes; its rows are handed on at [at].
  void _endTracker(double at) {
    final events = _pushTracker(_xn)..addAll(_tracker.finish());
    _trackerOn = false;
    _fastNarrowEvents(events, at);
  }

  /// _fast_narrow_events: each event's t moved to the timeline; a
  /// "template" event sets the measurement's tracker template, an "alert"
  /// or "report" event is a row with the rate window ending at its time (a
  /// StateError if there is none), handed on at [at].
  void _fastNarrowEvents(List<FastNarrowEvent> events, double at) {
    final off = _fnStart / fs;
    for (final ev in events) {
      final e = off == 0 ? ev : FastNarrowEvent(ev.kind, ev.t + off, ev.info);
      if (e.kind == 'template') {
        final tpl = e.info['template'] as bm.Template;
        patchOn.trackerTemplate = (
          start: tpl.start + off,
          end: tpl.end + off,
          t: e.t,
        );
        continue;
      }
      final w = _rateWin[pyRound(e.t * fs)];
      if (w == null) {
        throw StateError(
          'no rate window ends at ${e.t} s for the SVT tracker\'s ${e.kind}',
        );
      }
      final FastNarrowRow row = (
        t: e.t,
        kind: e.kind,
        usable: w.$1,
        leadOff: w.$2,
        event: e,
      );
      if (keepRows) fastNarrowRows.add(row);
      calls?.fastNarrow(at, row);
    }
  }

  /// _rate's part for the comparator: the report's beats ([RateReport.peaks],
  /// from the window's start) to the stream; all of them from the first
  /// rate window, then those at or after e - tick; a beat within [dedup] of
  /// the last one handed on (dropped or not) is dropped.
  void _addPeaks(int s, int e, List<int> peaks) {
    final first = _firstRate;
    _firstRate = false;
    for (final q in peaks) {
      final p = q + s;
      if (!first && p < e - tick) continue;
      final last = _lastPeak;
      _lastPeak = p;
      if (last == null || p - last > dedup) _stream.add(p);
    }
  }

  /// _comparator: the stream's beats in [s, e) whose cut is in the signal
  /// so far with every sample, in the stream's order, against [tplWide]; a
  /// beat run before keeps its answer (_cmp). Its row.
  ComparatorRow _comparator(int s, int e) {
    const part = 'the comparator';
    final tpl = tplWide!;
    final beats = <ComparatorBeat>[];
    for (final b in _stream) {
      if (b < s || b >= e || b - cutBefore < 0 || b + cutAfter > e) continue;
      if (_noData(b - cutBefore, b + cutAfter, part) != null) continue;
      final (p, ok) = _cmp[b] ??= _compare(
        _window(b - cutBefore, b + cutAfter, part),
        tpl,
      );
      beats.add((
        peak: b,
        p: p,
        unlike: TemplateComparator.isUnlike(p),
        plausible: ok,
      ));
    }
    final ComparatorRow row = (
      t: e / fs,
      start: s,
      end: e,
      beats: beats,
      noData: null,
    );
    if (keepRows) comparatorRows.add(row);
    return row;
  }

  /// One beat's cut against the wide template: P(ventricular), its input
  /// checked finite (G6), and the size check.
  (double, bool) _compare(Float64List cut, Float64List tpl) {
    final input = TemplateComparator.pairInputs(cut, tpl).input;
    _finite(input, 'the comparator');
    return (
      models.comparator(input),
      TemplateComparator.plausible(TemplateComparator.sizeRatio(cut, tpl)),
    );
  }

  /// _trim: forget the stream's beats (and their answers) no later beat
  /// window can need.
  void _trim(int e) {
    final lo = e - beatSamples - tick;
    if (_stream.isNotEmpty && _stream.first < lo) {
      _stream.removeWhere((b) => b < lo);
      _cmp.removeWhere((b, _) => b < lo);
    }
  }

  void _rhythm(int s, int e, double at) {
    const part = 'RhythmNet';
    final gap = _noData(s, e, part);
    final lead = _leadOff(s, e, part);
    final judged = _judge(s, e, part, line: BeatPost.rhythmLine);
    final mean = _orNull(judged.mean);
    Float32List? p;
    if (gap == null) {
      p = Float32List.fromList(
        models.rhythm(_input(_window(s, e, part), 'rhythm')),
      );
    }
    final RhythmRow row = (
      t: e / fs,
      start: s,
      end: e,
      p: p,
      usable: gap == null && judged.usable,
      leadOff: lead,
      mean: mean,
      noData: gap,
    );
    if (keepRows) rhythmRows.add(row);
    calls?.rhythm(at, row);
  }

  // ------------------------------------------------------------ trimming
  /// L1, after tick [e] (only with [keepSignalSec]): forget the samples no
  /// part can read any more, the oldest a part still needs or the floor,
  /// whichever is older; and the rate windows the SVT tracker's rows can no
  /// longer read.
  void _trimWear(int e) {
    final keep = keepSignalSec;
    if (keep == null) return;
    final next = e + tick;
    // the gate: its first block not run yet
    var lo = (_p5First + _p5.length) * gateSamples;
    // the beat window and the comparator's cut
    lo = math.min(lo, next - beatSamples - cutBefore);
    lo = math.min(lo, _track.keepFrom); // the beat check
    lo = math.min(lo, next - rateSamples); // the rate engine
    lo = math.min(lo, next - shockSamples); // ShockableNet
    lo = math.min(lo, next - rhythmSamples); // RhythmNet
    if (_trackerOn) lo = math.min(lo, _fnPushed); // the SVT tracker
    // patch-on, while it searches: a search a gap overlaps cannot run until
    // resumeAt moves it past the gap
    final search = patchOn.nextSearch;
    if (search != null && !_searchMissing(search.start, search.end)) {
      lo = math.min(lo, search.start);
    }
    lo = math.min(lo, _xn - pyRound(keep * fs)); // the floor
    // the rate windows: fast_narrow.dart's keepSec before e, and from the
    // tracker's oldest report waiting (its t moved to the timeline as
    // _fastNarrowEvents moves it)
    var from = e - pyRound(keepSec * fs);
    final waiting = _trackerOn ? _tracker.oldestPendingReport : null;
    if (waiting != null) {
      from = math.min(from, pyRound((waiting + _fnStart / fs) * fs));
    }
    _rateWin.removeWhere((end, _) => end < from);
    final first = math.max(_first, math.max(0, lo));
    if (first == _first) return;
    _first = first;
    timeline.trimBefore(first);
    final block = first ~/ gateSamples;
    if (block > _p5First) {
      _p5.removeRange(0, block - _p5First);
      _p5First = block;
    }
  }

  // ------------------------------------------------------------ helpers
  /// A part would read [sample]: a StateError when it is trimmed (L1).
  void _check(int sample, String part) {
    if (sample < _first) {
      throw StateError(
        '$part reads sample $sample, trimmed already (kept from sample '
        '$_first)',
      );
    }
  }

  /// The filtered samples [s, e) by sample number, as a view.
  Float64List _window(int s, int e, String part) {
    _check(s, part);
    return Float64List.sublistView(_x, s - _xBase, e - _xBase);
  }

  /// [noData] on the timeline's flags of [s, e), by sample number.
  GapCause? _noData(int s, int e, String part) {
    _check(s, part);
    return noData(timeline.flagsOf(s, e), 0, e - s);
  }

  /// [leadOff] on the timeline's flags of [s, e), by sample number.
  bool? _leadOff(int s, int e, String part) {
    _check(s, part);
    return leadOff(timeline.flagsOf(s, e), 0, e - s);
  }

  /// [BeatPost.judge] on the gate's blocks kept, [s] and [e] moved with
  /// them; a StateError when a block it reads is trimmed (L1).
  BeatUsable _judge(
    int s,
    int e,
    String part, {
    double line = BeatPost.morphologyLine,
  }) {
    if (math.max(0, s) ~/ gateSamples < _p5First) {
      throw StateError(
        '$part reads the gate block of sample $s, trimmed already (kept '
        'from block $_p5First)',
      );
    }
    final off = _p5First * gateSamples;
    return BeatPost.judge(_p5, s - off, e - off, line: line);
  }

  /// The window normalised for a model, checked finite (G6).
  static Float32List _input(Float64List x, String model) {
    final z = GateFramer.normalize(x);
    _finite(z, model);
    return z;
  }

  /// The wide template prepared for the wide baseline, checked finite (G6).
  static Float32List _input64(Float64List template, String model) {
    final z = WideBaseline.prep(template);
    _finite(z, model);
    return z;
  }

  static void _finite(List<double> z, String model) {
    for (var i = 0; i < z.length; i++) {
      if (!z[i].isFinite) {
        throw StateError('$model would get a value that is not a number');
      }
    }
  }

  static double? _orNull(double? v) => v == null || v.isNaN ? null : v;

  /// app_reference.py _no_data: null when every sample of [start, end) came;
  /// else why some did not: the patch first (with a lead off among the
  /// samples that came too), then the link, then intended.
  static GapCause? noData(Int8List flags, int start, int end) {
    var any = false, patch = false, bluetooth = false;
    for (var i = math.max(0, start); i < end; i++) {
      final f = flags[i];
      if (f >= 2) any = true;
      if (f == GapCause.patch.code || f == 1) patch = true;
      if (f == GapCause.bluetooth.code) bluetooth = true;
    }
    if (!any) return null;
    if (patch) return GapCause.patch;
    return bluetooth ? GapCause.bluetooth : GapCause.intended;
  }

  /// app_reference.py _lead_off: of the samples of [start, end) that came
  /// (flag under 2), true when one was taken with a lead off (1), false
  /// when there are some and all were taken with the leads on (0), else
  /// null.
  static bool? leadOff(Int8List flags, int start, int end) {
    var came = 0, on = 0;
    for (var i = start; i < end; i++) {
      final f = flags[i];
      if (f >= 2) continue;
      if (f == 1) return true;
      came++;
      if (f == 0) on++;
    }
    return came > 0 && on == came ? false : null;
  }
}
