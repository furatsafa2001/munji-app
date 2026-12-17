import 'dart:math' as math;
import 'dart:typed_data';

import '../services/device_config.dart';
import 'ai_timeline.dart';
import 'beat_windows.dart';
import 'decision_layer.dart';
import 'gate_frames.dart';
import 'packet_stream.dart';
import 'stream_filter.dart';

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
typedef AiModels = ({
  double Function(Float32List frame) gate,
  Float32List Function(Float32List window) beat,
  double Function(Float32List window) shockable,
  Float32List Function(Float32List window) rhythm,
  double Function(Float64List z) pVt,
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

/// The signal side of munji-ai's reference on the AI path's timeline:
/// munji_ai/inference/app_reference.py AppReference (push, stop, missing,
/// _resume, finish, _run_ticks, _tick, _gate_blocks, _usable, _lead_off,
/// _no_data, _beat_window, _beat_window_no_data, _shockable, _rhythm),
/// section "Gaps and new measurements". It listens to its [timeline] and
/// works as the samples come.
///
/// - The filter: the samples go through a [StreamFilter] as they come. When
///   they stop, it is flushed (its last samples are final then); missing
///   samples go into the filtered signal as NaN, in their place; when the
///   samples come back, a new filter starts, in the same measurement as in
///   a new one.
/// - Ticks every 625 samples of the filtered signal (each window ends on
///   this 2.5 s grid). The grid goes on over a gap and over a new
///   measurement: a new session starts from a new AiSignal.
/// - Each tick, in order: the gate's new 5 s blocks, the beat window (20 s
///   every 10 s), ShockableNet (5 s every 2.5 s), RhythmNet (30 s every
///   15 s). A block or window with a sample missing runs no model: its row
///   says why ([GapCause]: patch first, then bluetooth, then intended).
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
/// Not here: patch-on, the comparator, the rate engine, the SVT tracker and
/// the decision layer; the app's clock (it waits for the engineer's test,
/// stage 2b); trimming the wear for live data: the whole wear is kept, as
/// the reference keeps it.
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
  void samplesResumed(bool newMeasurement) => _filter = StreamFilter();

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
    if (e >= beatSamples && (e - beatSamples) % beatStride == 0) {
      _beatWindow(e - beatSamples, e, flags);
    }
    if (e >= shockSamples && (e - shockSamples) % shockStride == 0) {
      _shockable(e - shockSamples, e, flags);
    }
    if (e >= rhythmSamples && (e - rhythmSamples) % rhythmStride == 0) {
      _rhythm(e - rhythmSamples, e, flags);
    }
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
