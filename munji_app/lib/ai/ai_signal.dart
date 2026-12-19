import 'dart:math' as math;
import 'dart:typed_data';

import '../services/device_config.dart';
import 'ai_timeline.dart';
import 'beat_track.dart';
import 'beat_windows.dart';
import 'decision_layer.dart';
import 'gate_frames.dart';
import 'p_wave.dart';
import 'packet_stream.dart';
import 'patch_on.dart';
import 'rate_engine.dart' show analyse;
import 'rate_rules.dart' show BeatUpdate, RateReport;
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

/// The signal side of munji-ai's reference on the AI path's timeline:
/// munji_ai/inference/app_reference.py AppReference (push, stop, missing,
/// _resume, finish, _run_ticks, _tick, _gate_blocks, _usable, _lead_off,
/// _no_data, _beat_window, _beat_window_no_data, _comparator, _shockable,
/// _rate, _rate_no_data, _rhythm, _trim), section "Gaps and new
/// measurements". It listens to its [timeline] and works as the samples
/// come.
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
///   engine's report (40 s,
///   every tick), ShockableNet (5 s every 2.5 s), the rate row, RhythmNet
///   (30 s every 15 s); the report comes before ShockableNet as the
///   reference hands it on with it. A block or window with a sample
///   missing runs no model and no rate engine: its row says why
///   ([GapCause]: patch first, then bluetooth, then intended).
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
///   reads x[0:e] from the start of the wear, as the reference does.
/// - usable and mean: [BeatPost.judge] on the gate's blocks the window
///   reads, at the stage's line (morphology for the beat window, rhythm for
///   ShockableNet and RhythmNet). A block with a sample missing gives a
///   mean that is not a number: null here, and not usable.
/// - lead_off: of the samples of the window that came, true when one was
///   taken with a lead off, false when all were taken with the leads on,
///   null otherwise (none came, or the lead was not reported).
/// - No model ever gets a value that is not a number (G6 in munji-ai): a
///   StateError if one would.
/// - The timeline's mark_lead_off check: samples a tick has read already
///   cannot be marked (a StateError), as app_reference.py.
///
/// Not here: the calls to the decision layer (patch-on's on_patch_template
/// and set_baseline, on_rate, on_beat_check and on_template_beats come with
/// the calls stage), the SVT tracker's template, the SVT tracker and the
/// decision layer; the app's clock (it waits for the engineer's test, stage
/// 2b); trimming the wear for live data: the whole wear is kept, as the
/// reference keeps it (only the comparator's beats are trimmed, _trim).
class AiSignal implements TimelineListener {
  AiSignal(this.models);

  final AiModels models;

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
  int _xn = 0;
  int _nextTick = tick;
  bool _finished = false;
  final List<double> _p5 = [];

  final List<GateRow> gateRows = [];
  final List<BeatRow> beatRows = [];
  final List<ShockRow> shockRows = [];
  final List<RhythmRow> rhythmRows = [];
  final List<RateRow> rateRows = [];
  final List<ComparatorRow> comparatorRows = [];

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

  /// The filtered signal, final samples only, NaN where missing. A view:
  /// read only.
  Float64List get filtered => Float64List.sublistView(_x, 0, _xn);

  /// The first tick not run yet (in samples).
  int get nextTick => _nextTick;

  /// The end of the wear: the filter's last samples and the windows they
  /// end. Samples after it are refused.
  void finish() {
    if (_finished) return;
    if (!timeline.stopped) _append(_filter.flush());
    _runTicks();
    beatChecks.add(_track.flush(filtered));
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
    _runTicks();
  }

  @override
  void samplesMissing(int n) {
    _grow(_xn + n);
    _x.fillRange(_xn, _xn + n, double.nan);
    _xn += n;
    _runTicks();
  }

  @override
  void samplesResumed(bool newMeasurement) {
    _filter = StreamFilter();
    _stream.clear();
    _lastPeak = null;
    _firstRate = true;
    _cmp.clear();
    final start = timeline.samples; // the timeline adds the measurement after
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
    _x.setRange(_xn, _xn + y.length, y);
    _xn += y.length;
  }

  void _grow(int need) {
    if (need <= _x.length) return;
    _x = Float64List(math.max(need, 2 * _x.length))..setRange(0, _xn, _x);
  }

  // ------------------------------------------------------------ ticks
  void _runTicks() {
    while (_nextTick <= _xn) {
      _tick(_nextTick);
      _nextTick += tick;
    }
  }

  void _tick(int e) {
    final flags = timeline.flags;
    _gateBlocks(e, flags);
    _patchOn(e, flags);
    if (e >= beatSamples && (e - beatSamples) % beatStride == 0) {
      _beatWindow(e - beatSamples, e, flags);
    }
    final rateGap = e >= rateSamples ? noData(flags, e - rateSamples, e) : null;
    final report = e >= rateSamples && rateGap == null
        ? analyse(_window(e - rateSamples, e), pWave: pWave)
        : null;
    if (e >= shockSamples && (e - shockSamples) % shockStride == 0) {
      _shockable(e - shockSamples, e, flags);
    }
    if (e >= rateSamples) _rate(e - rateSamples, e, flags, report, rateGap);
    if (e >= rhythmSamples && (e - rhythmSamples) % rhythmStride == 0) {
      _rhythm(e - rhythmSamples, e, flags);
    }
    _trim(e);
  }

  void _gateBlocks(int e, Int8List flags) {
    final k = e ~/ gateSamples;
    for (var b = _p5.length; b < k; b++) {
      final s = b * gateSamples;
      double? p;
      if (noData(flags, s, s + gateSamples) == null) {
        p = models.gate(_input(_window(s, s + gateSamples), 'gate'));
      }
      _p5.add(p ?? double.nan);
      gateRows.add((start: s, p: p));
    }
  }

  /// _patch_on, up to the decision layer's calls.
  void _patchOn(int e, Int8List flags) {
    final found = patchOn.tick(
      e,
      filtered,
      (s, end) => noData(flags, s, end) != null,
      (w) => models.wide(_input64(w, 'the wide baseline')),
    );
    if (found == null) return;
    tplWide = found.wide;
    pWave = found.pWave;
  }

  void _beatWindow(int s, int e, Int8List flags) {
    final gap = noData(flags, s, e);
    final judged = BeatPost.judge(_p5, s, e);
    final mean = _orNull(judged.mean);
    if (gap != null) {
      beatRows.add((
        t: e / fs,
        start: s,
        end: e,
        usable: false,
        beats: const [],
        mean: mean,
        margin: null,
        noData: gap,
      ));
      if (tplWide != null) {
        comparatorRows.add((
          t: e / fs,
          start: s,
          end: e,
          beats: const [],
          noData: gap,
        ));
      }
      beatChecks.add(_track.addWindow(_window(0, e), s, false, const []));
      return;
    }
    var beats = <(int, String)>[];
    double? margin;
    if (judged.usable) {
      final probs = models.beat(_input(_window(s, e), 'beat'));
      beats = [
        for (final ev in BeatPost.events(
          BeatPost.cleanMask(BeatPost.argmax(probs)),
        ))
          (s + ev.centre, ev.name),
      ];
      margin = BeatPost.margin(probs);
    }
    beatRows.add((
      t: e / fs,
      start: s,
      end: e,
      usable: judged.usable,
      beats: beats,
      mean: mean,
      margin: margin,
      noData: null,
    ));
    if (tplWide != null) _comparator(s, e, flags);
    beatChecks.add(
      _track.addWindow(_window(0, e), s, judged.usable, [
        for (final b in beats) b.$1,
      ]),
    );
  }

  void _shockable(int s, int e, Int8List flags) {
    final gap = noData(flags, s, e);
    final lead = leadOff(flags, s, e);
    final judged = BeatPost.judge(_p5, s, e, line: BeatPost.rhythmLine);
    final mean = _orNull(judged.mean);
    if (gap != null) {
      shockRows.add((
        t: e / fs,
        start: s,
        end: e,
        p: null,
        pVt: null,
        usable: false,
        leadOff: lead,
        mean: mean,
        noData: gap,
      ));
      return;
    }
    final x = _window(s, e);
    final p = models.shockable(_input(x, 'shockable'));
    double? pVt;
    if (p >= const DecisionConfig().shockThreshold) {
      final z = GateFramer.normalize64(x);
      _finite(z, 'the namer');
      pVt = models.pVt(z);
    }
    shockRows.add((
      t: e / fs,
      start: s,
      end: e,
      p: p,
      pVt: pVt,
      usable: judged.usable,
      leadOff: lead,
      mean: mean,
      noData: null,
    ));
  }

  /// _rate and _rate_no_data: [report] made by _tick, null when [gap].
  void _rate(int s, int e, Int8List flags, RateReport? report, GapCause? gap) {
    final judged = BeatPost.judge(_p5, s, e, line: BeatPost.rhythmLine);
    rateRows.add((
      t: e / fs,
      start: s,
      end: e,
      usable: gap == null && judged.usable,
      leadOff: leadOff(flags, s, e),
      mean: _orNull(judged.mean),
      report: report,
      pWave: pWave != null,
      noData: gap,
    ));
    if (report != null) _addPeaks(s, e, report.peaks);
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
  /// beat run before keeps its answer (_cmp).
  void _comparator(int s, int e, Int8List flags) {
    final tpl = tplWide!;
    final beats = <ComparatorBeat>[];
    for (final b in _stream) {
      if (b < s || b >= e || b - cutBefore < 0 || b + cutAfter > e) continue;
      if (noData(flags, b - cutBefore, b + cutAfter) != null) continue;
      final (p, ok) = _cmp[b] ??= _compare(
        _window(b - cutBefore, b + cutAfter),
        tpl,
      );
      beats.add((
        peak: b,
        p: p,
        unlike: TemplateComparator.isUnlike(p),
        plausible: ok,
      ));
    }
    comparatorRows.add((
      t: e / fs,
      start: s,
      end: e,
      beats: beats,
      noData: null,
    ));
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

  void _rhythm(int s, int e, Int8List flags) {
    final gap = noData(flags, s, e);
    final lead = leadOff(flags, s, e);
    final judged = BeatPost.judge(_p5, s, e, line: BeatPost.rhythmLine);
    final mean = _orNull(judged.mean);
    Float32List? p;
    if (gap == null) {
      p = Float32List.fromList(models.rhythm(_input(_window(s, e), 'rhythm')));
    }
    rhythmRows.add((
      t: e / fs,
      start: s,
      end: e,
      p: p,
      usable: gap == null && judged.usable,
      leadOff: lead,
      mean: mean,
      noData: gap,
    ));
  }

  // ------------------------------------------------------------ helpers
  Float64List _window(int s, int e) => Float64List.sublistView(_x, s, e);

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
