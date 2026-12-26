import 'dart:collection';
import 'dart:math' as math;

import 'beat_track.dart' show beatDedupSec, beatStrideSec;
import 'fast_narrow.dart';
import 'packet_stream.dart' show GapCause;
import 'rate_rules.dart';

// The decision layer, munji_ai/decision/decision_layer.py of munji-ai: model
// scores in, the alerts a person sees out (its module docstring has every
// rule and where it comes from). munji-ai's code is the reference: where this
// file and it differ, this file is wrong.
//
// Here so far, checked against exports/decision_golden_v2.json by
// test/ai_port/decision_port_test.dart:
// - Part 8-1: DecisionConfig, Alert, _Episode (N of M, one alert per
//   episode), and DecisionLayer's on_shockable (VF/VT and check_patch) and
//   on_rhythm (AF/AFL), with _emit's route (who is told).
// - Part 8-2: on_rate (the rate families' episodes, the poor_signal notice,
//   the window counts), on_beat_check and flush (the windows that wait for
//   the beat model's check, released, checked and trimmed; an asystole sent
//   at once, never held), and _shock_recent for ventricular_activity. The
//   rules themselves: rate_rules.dart.
// - Part 8-3: on_beats and on_template_beats, with the beat bookkeeping
//   (_add_beat, _close_run, _pattern_step, _break_beats,
//   _update_hour_burden, _example: beat counts, daily beats, the peak hour's
//   burden, NSVT and long runs, couplets and triplets, bigeminy and
//   trigeminy, ectopy examples, beat windows); the WCT alert from the beat
//   model's beats (_vt_check) or by template (_template_vt_check), through
//   _vt_step, so _vt_active is live where 8-1 and 8-2 read it; and the
//   VF/VT alert's evidence beats_guess (_vfvt_guess).
// - Part 8-4: on_fast_narrow (with _possible_vt_open and _tachy_told; its
//   events: fast_narrow.dart FastNarrowEvent), set_baseline and
//   on_patch_template; the recording requests (RecordingRequest, RECORD_ON,
//   _keep_ecg: an alert's evidence save_ecg, each ectopy example's strip,
//   take_recording_requests); and report(), as app_golden.plain gives it.
//
// Not here:
// - Switches off in munji-ai's config. They stay in DecisionConfig; a
//   DecisionLayer made with one on throws UnsupportedError until it is
//   ported:
//   - ownBeatCheck (config.OWN_BEAT_CHECK = False): the own-beat check, with
//     its input (on_shockable's beats) and its state (_own, _own_since,
//     _shock_held, vfvt_held). Off, no ShockableNet episode is held.
//   - vfvtNaming (config.VFVT_NAMING_ENABLED = False): the alert named VF or
//     VT. Off, it is "VF/VT" and the namer's name is only its evidence
//     shadow_name, as in munji-ai.
//   - gateShockableOnQuality (DecisionConfig.gate_shockable_on_quality =
//     False): the quality gate silencing ShockableNet.
//   - rateVote (config.RATE_VOTE = False): window agreement (_vote_step,
//     _analysed and the windows' analysed, rate_vote_held and
//     rate_vote_unsure). Off, a rate episode starts on one window.
//   report() gives the fields of these three as munji-ai does while they
//   are off: vfvt_held [] and rate_vote {rule: null, held and unsure 0}.
// - The findings the gap search withheld (_keep_withheld,
//   gap_search_withheld): gap_search.GAP_SEARCH is off in munji-ai, the
//   Dart rate engine has no gap search, and the Dart RateReport carries no
//   withheld, so _keep_withheld has nothing to read. report() gives
//   gap_search_withheld [], as munji-ai does while it is off.

/// decision_layer.py DecisionConfig: the same defaults, each from where
/// munji-ai takes it.
class DecisionConfig {
  const DecisionConfig({
    this.shockThreshold = 0.56,
    this.shockRule = (4, 6),
    this.shockEpisodeEnd = 12,
    this.afThreshold = 0.60,
    this.afRule = (4, 6),
    this.afEpisodeEnd = 40,
    this.afRealertS = 24 * 3600.0,
    this.leadOffRule = (4, 6),
    this.poorSignalRule = (9, 12),
    this.gateShockableOnQuality = false,
    this.ventricularHold = const ['fast_narrow'],
    this.rateEpisodeEnd = 6,
    this.vfvtNaming = false,
    this.ownBeatCheck = false,
    this.ownBeatKeepMedian = false,
    this.vfvtZone = (0.1, 0.9),
    this.beatCheck = true,
    this.beatCheckTachy = true,
    this.beatCheckPause = false,
    this.beatCheckMaxWait = 20.0,
    this.rateVote,
  });

  /// config.SHOCKABLE_THRESHOLD: a ShockableNet window is positive at
  /// P(shockable) >= this.
  final double shockThreshold;

  /// config.CONFIRMATION["vf"]: (n, m), n positive windows of the last m.
  final (int, int) shockRule;

  /// Negative windows (30 s) that close an episode (DecisionConfig).
  final int shockEpisodeEnd;

  /// A RhythmNet window is AF at P(AF) >= this (DecisionConfig).
  final double afThreshold;

  /// config.CONFIRMATION["af"]: (n, m).
  final (int, int) afRule;

  /// Windows without AF (10 min) that close an episode (DecisionConfig).
  final int afEpisodeEnd;

  /// At most one AF alert per this many seconds (DecisionConfig: a day).
  final double afRealertS;

  /// Lead-off windows, (n, m), that raise check_patch (DecisionConfig).
  final (int, int) leadOffRule;

  /// More than 2/3 of the rate windows of the last 30 s (DecisionConfig).
  final (int, int) poorSignalRule;

  /// The quality gate silences ShockableNet (DecisionConfig: no). Not
  /// ported: on throws UnsupportedError.
  final bool gateShockableOnQuality;

  /// Held while ShockableNet saw danger or a WCT episode is open
  /// (DecisionConfig).
  final List<String> ventricularHold;

  /// Windows without the finding that close a rate episode (DecisionConfig).
  final int rateEpisodeEnd;

  /// config.VFVT_NAMING_ENABLED. Not ported: on throws UnsupportedError.
  final bool vfvtNaming;

  /// config.OWN_BEAT_CHECK. Not ported: on throws UnsupportedError.
  final bool ownBeatCheck;

  /// config.OWN_BEAT_KEEP_MEDIAN (read by the own-beat check only).
  final bool ownBeatKeepMedian;

  /// config.VFVT_NAME_ZONE: P(VT) at or below the first, VF; at or above the
  /// second, VT.
  final (double, double) vfvtZone;

  /// config.BEAT_CHECK.
  final bool beatCheck;

  /// config.BEAT_CHECK_TACHY: the tachy family waits for the beat check too.
  final bool beatCheckTachy;

  /// config.BEAT_CHECK_PAUSE: the absence family waits for it too (off:
  /// decided at once).
  final bool beatCheckPause;

  /// config.BEAT_CHECK_MAX_WAIT_SEC (config.WINDOW_SEC["beat"]).
  final double beatCheckMaxWait;

  /// config.RATE_VOTE_RULE while config.RATE_VOTE is on, else null (no
  /// window agreement); config.RATE_VOTE is off. Not ported: set throws
  /// UnsupportedError.
  final (int, int)? rateVote;
}

/// decision_layer.py Alert.
class Alert {
  Alert(
    this.t,
    this.kind,
    this.severity,
    this.source, [
    this.detail = '',
    Map<String, Object?>? evidence,
  ]) : evidence = evidence ?? {};

  final double t;
  final String kind;
  final String severity;
  final String source;
  final String detail;
  final Map<String, Object?> evidence;
}

/// decision_layer.py _Episode: N-of-M confirmation with once-per-episode
/// firing.
class _Episode {
  _Episode((int, int) rule, this.endAfter) : n = rule.$1, m = rule.$2;

  final int n;
  final int m;
  final int endAfter;

  /// The last m windows (Python's deque(maxlen=m)).
  final ListQueue<bool> recent = ListQueue<bool>();
  bool active = false;
  int quiet = 0;

  /// True exactly once, when an episode is confirmed.
  bool step(bool positive) {
    recent.addLast(positive);
    while (recent.length > m) {
      recent.removeFirst();
    }
    if (active) {
      quiet = positive ? 0 : quiet + 1;
      if (quiet >= endAfter) {
        active = false;
        quiet = 0;
        recent.clear();
      }
      return false;
    }
    if (recent.where((p) => p).length >= n) {
      active = true;
      quiet = 0;
      return true;
    }
    return false;
  }

  /// copy.deepcopy of the episode: the same state, stepped apart.
  _Episode copy() => _Episode((n, m), endAfter)
    ..recent.addAll(recent)
    ..active = active
    ..quiet = quiet;
}

/// decision_layer.py _Waiting: a rate window whose checked families'
/// findings wait for the beat check (the window agreement's analysed: not
/// ported, DecisionConfig.rateVote).
class _Waiting {
  _Waiting(this.t, this.found, this.asystole);

  final double t;

  /// Its counted findings of those families.
  final List<Finding> found;

  /// One of them is an asystole (sent at once, never held).
  final bool asystole;
}

/// A run of PVCs fast enough for VT (decision_layer.py nsvt and long_runs):
/// its first and last beat (s), its beats and its rate.
typedef VtRun = ({double start, double end, int beats, double bpm});

/// decision_layer.py ectopy_examples: the first finding of a kind in a day,
/// its first and last beat, and its example strip [start, end) (s).
typedef EctopyExample = ({
  String kind,
  double firstBeat,
  double lastBeat,
  double start,
  double end,
});

/// decision_layer.py DecisionLayer, parts 8-1, 8-2 and 8-3 (the comment at
/// the top of this file).
class DecisionLayer {
  DecisionLayer([DecisionConfig? cfg])
    : this._(_supported(cfg ?? const DecisionConfig()));

  DecisionLayer._(this.cfg)
    : _shock = _Episode(cfg.shockRule, cfg.shockEpisodeEnd),
      _af = _Episode(cfg.afRule, cfg.afEpisodeEnd),
      _lead = _Episode(cfg.leadOffRule, cfg.shockEpisodeEnd),
      _poor = _Episode(cfg.poorSignalRule, cfg.shockEpisodeEnd);

  final DecisionConfig cfg;

  final _Episode _shock;

  /// Positive or not, per window (the last m).
  final ListQueue<bool> _shockRecent = ListQueue<bool>();

  /// P(VT) per window, null if negative (the last m).
  final ListQueue<double?> _shockPvt = ListQueue<double?>();

  /// This episode's alert was sent.
  bool _shockAlerted = false;

  final _Episode _af;
  final _Episode _lead;
  final _Episode _poor;

  /// Each rate family's episode, made when first needed.
  final Map<String, _Episode> _rate = {};

  /// Each open rate episode's level sent so far.
  final Map<String, String> _rateLevel = {};

  /// _rate_sent: each open rate episode's last alert sent, (t, kind). An
  /// escalation names it (evidence replaces {t, kind}; task 9, the team's
  /// decision of 26 December 2026): one event, the earlier alert closed as
  /// escalated. An alert held back was not sent and is never named; a new
  /// episode starts with nothing sent.
  final Map<String, (double, String)> _rateSent = {};
  final Map<String, Map<String, int>> _rateReportWindows = {};
  int _noDataWindows = 0;
  int _leadOffWindows = 0;
  int _poorSignalWindows = 0;
  int _rateWindows = 0;
  int _rateWindowsAnalysed = 0;
  double _lastAfAlert = double.negativeInfinity;
  int _afWindows = 0;
  int _rhythmWindows = 0;
  int _otherWindows = 0;
  final List<Alert> _alerts = [];

  // beats (on_beats)

  /// (t, class), usable windows only.
  final ListQueue<(double, String)> _beats = ListQueue();

  /// (t, class) as received, for naming (_vfvtGuess).
  final ListQueue<(double, String)> _raw = ListQueue();
  double _lastBeatT = double.negativeInfinity;
  double _lastRawT = double.negativeInfinity;
  double _lastBeatsCall = double.negativeInfinity;

  /// Usable beats continuous since.
  double? _coverageStart;
  final Map<String, int> _beatCounts = {'N': 0, 'PAC': 0, 'PVC': 0};

  /// Day index -> [beats, PVCs].
  final Map<int, List<int>> _dailyBeats = {};
  ({double t, double burden, int beats})? _peakHourBurden;

  /// Times of the current PVC run.
  List<double> _run = [];
  final List<VtRun> _nsvt = [];
  final List<VtRun> _longRuns = [];

  /// Normal beats since the last PVC.
  int _sinceV = 0;
  final Map<String, int> _cycles = {'bigeminy': 0, 'trigeminy': 0};
  final Map<String, int> _patterns = {'bigeminy': 0, 'trigeminy': 0};
  final Map<String, int> _runs = {'couplets': 0, 'triplets': 0};

  /// A WCT episode is open.
  bool _vtActive = false;
  double _vtLastTrue = double.negativeInfinity;

  /// What opened the WCT episode: "beats", "template" or "baseline"
  /// (onFastNarrow); _possibleVtOpen reads it.
  String? _vtSource;
  final List<EctopyExample> _ectopyExamples = [];

  /// (day, kind) of the examples kept.
  final Set<(int, String)> _examplesKept = {};
  int _beatWindows = 0;
  int _beatWindowsAnalysed = 0;
  final List<RecordingRequest> _recordingRequests = [];
  int _recordingsTaken = 0;

  // fast narrow rhythm: every event the tracker sent, and what became of it
  final List<FastNarrowLogEntry> _fastNarrowLog = [];

  // the patient's own beat, from the wide-baseline model (null: not known
  // yet)
  bool? _baselineWide;
  double? _baselineP;

  // the patient's QRS size on this patch's template (onPatchTemplate)
  double? _patchQrsMv;
  int _smallTries = 0;

  // ventricular rhythm by template (comparator verdicts per beat)

  /// (t, unlike, plausible), usable windows only.
  final ListQueue<(double, bool, bool)> _tb = ListQueue();
  double _tbLast = double.negativeInfinity;

  /// Usable comparator beats continuous since.
  double? _tbCov;

  // the beat model's check before brady and tachycardia alerts, and pauses
  // with its switch (on_beat_check)

  /// On from the first onBeatCheck.
  bool _bcOn = false;

  /// The latest time any input brought.
  double _now = double.negativeInfinity;

  /// Rate windows whose checked families wait (_checkedFamilies).
  final ListQueue<_Waiting> _waiting = ListQueue<_Waiting>();

  /// Final beat-model beats (samples), placed and floored.
  final List<int> _bcBeats = [];

  /// Analysed beat-window spans (samples), merged.
  List<(int, int)> _bcSpans = [];

  /// Beats and spans are final before this sample.
  int _bcFinal = -1;

  /// The latest asystole sent when its window came.
  double _asysToldT = double.negativeInfinity;
  final Map<String, int> _beatCheckCounts = {
    'checked': 0,
    'unchecked': 0,
    'held_brady': 0,
    'held_pause': 0,
    'held_tachy': 0,
  };

  /// Every alert sent, in order.
  List<Alert> get alerts => UnmodifiableListView(_alerts);

  /// RhythmNet windows counted (usable, leads not off).
  int get rhythmWindows => _rhythmWindows;

  /// ... of them AF.
  int get afWindows => _afWindows;

  /// ... of them OTHER.
  int get otherWindows => _otherWindows;

  /// Every rate window seen (onRate).
  int get rateWindows => _rateWindows;

  /// ... gate-accepted, leads not off, no samples missing.
  int get rateWindowsAnalysed => _rateWindowsAnalysed;

  /// ... with samples missing.
  int get noDataWindows => _noDataWindows;

  /// ... with the leads off (and no samples missing).
  int get leadOffWindows => _leadOffWindows;

  /// ... the gate rejected, with the leads on and no samples missing.
  int get poorSignalWindows => _poorSignalWindows;

  /// rate_report_windows: family -> severity -> the windows whose most
  /// severe report-only finding of the family it was.
  Map<String, Map<String, int>> get rateReportWindows => {
    for (final e in _rateReportWindows.entries) e.key: Map.of(e.value),
  };

  /// beat_check_counts: rate windows checked, unchecked, and those in which
  /// the check held a brady finding, a pause, a tachy finding.
  Map<String, int> get beatCheckCounts => UnmodifiableMapView(_beatCheckCounts);

  /// The rate windows still waiting for the beat check (report()'s
  /// beat_check "waiting").
  int get waitingWindows => _waiting.length;

  /// beat_counts: the beats counted (usable windows, deduped), by class.
  Map<String, int> get beatCounts => UnmodifiableMapView(_beatCounts);

  /// daily_beats: day index -> its beats and PVCs.
  Map<int, ({int beats, int pvc})> get dailyBeats => {
    for (final e in _dailyBeats.entries)
      e.key: (beats: e.value[0], pvc: e.value[1]),
  };

  /// peak_hour_burden: the hour (ending at t) with the highest PVC burden,
  /// with its beats; null until an hour of enough beats.
  ({double t, double burden, int beats})? get peakHourBurden => _peakHourBurden;

  /// nsvt: PVC runs over VT_MIN_BPM, under VT_SUSTAINED_SEC.
  List<VtRun> get nsvt => UnmodifiableListView(_nsvt);

  /// long_runs: PVC runs over VT_MIN_BPM, of VT_SUSTAINED_SEC or more.
  List<VtRun> get longRuns => UnmodifiableListView(_longRuns);

  /// runs: couplets and triplets.
  Map<String, int> get runs => UnmodifiableMapView(_runs);

  /// patterns: bigeminy and trigeminy episodes.
  Map<String, int> get patterns => UnmodifiableMapView(_patterns);

  /// ectopy_examples: one per kind a day.
  List<EctopyExample> get ectopyExamples =>
      UnmodifiableListView(_ectopyExamples);

  /// beat_windows: every beat window seen (onBeats).
  int get beatWindows => _beatWindows;

  /// beat_windows_analysed: ... the gate passed at the morphology line.
  int get beatWindowsAnalysed => _beatWindowsAnalysed;

  /// recording_requests: every ECG strip asked for, in order.
  List<RecordingRequest> get recordingRequests =>
      UnmodifiableListView(_recordingRequests);

  /// fast_narrow_log: every alert or report event onFastNarrow took, with
  /// its outcome and a copy of its info.
  List<FastNarrowLogEntry> get fastNarrowLog =>
      UnmodifiableListView(_fastNarrowLog);

  /// baseline_wide: the wide-baseline model's answer (setBaseline); null
  /// until set.
  bool? get baselineWide => _baselineWide;

  /// baseline_p: its P(wide), null if not given.
  double? get baselineP => _baselineP;

  /// patch_qrs_mv: the patient's QRS size on this patch's latest template
  /// (onPatchTemplate), mV; null until one.
  double? get patchQrsMv => _patchQrsMv;

  /// _vt_active: a WCT episode is open.
  bool get vtActive => _vtActive;

  /// What app_reference.py _call traces as "held" (8-5): the hold on a rate
  /// warning while a VF/VT alert or a WCT episode is open
  /// (_shock_alert_open() or _vt_active, as _rate_step reads it).
  bool get priorityHold => _shockAlertOpen() || _vtActive;

  static DecisionConfig _supported(DecisionConfig c) {
    String? off;
    if (c.ownBeatCheck) {
      off = 'ownBeatCheck (config.OWN_BEAT_CHECK)';
    } else if (c.vfvtNaming) {
      off = 'vfvtNaming (config.VFVT_NAMING_ENABLED)';
    } else if (c.gateShockableOnQuality) {
      off = 'gateShockableOnQuality';
    } else if (c.rateVote != null) {
      off = 'rateVote (config.RATE_VOTE)';
    }
    if (off != null) {
      throw UnsupportedError(
        'DecisionConfig.$off is not ported to the app yet: '
        'it needs porting first',
      );
    }
    return c;
  }

  /// on_shockable: one ShockableNet window ending at [t].
  ///
  /// [rateBpm]: the rate report's bpm, the only thing on_shockable reads of
  /// it; null when there is no report. [usable]: read only by
  /// gateShockableOnQuality (not ported). [pVt]: the namer's P(VT), or null
  /// when it did not run; read only when the window is positive. [noData]:
  /// samples of this window are missing, and why (decision_layer.py, No
  /// data); [pShockable] is then not read.
  List<Alert> onShockable(
    double t,
    double pShockable, {
    double? rateBpm,
    bool usable = true,
    bool? leadOff,
    double? pVt,
    GapCause? noData,
  }) {
    final out = <Alert>[];
    final detached = checkPatchDetail.containsKey(noData);
    final cause = detached ? noData! : GapCause.patch;
    if (_lead.step(leadOff == true || detached)) {
      out.add(
        Alert(t, 'check_patch', 'info', 'device', checkPatchDetail[cause]!, {
          'cause': cause.name,
          'audience': checkPatchAudience,
        }),
      );
    }
    // the own-beat check's beats: not here (ownBeatCheck)
    // gateShockableOnQuality would silence an unusable window too: not here
    final silenced = leadOff == true || noData != null;
    final positive = !silenced && pShockable >= cfg.shockThreshold;
    _shockRecent.addLast(positive);
    while (_shockRecent.length > cfg.shockRule.$2) {
      _shockRecent.removeFirst();
    }
    _shockPvt.addLast(positive ? _probability(pVt) : null);
    while (_shockPvt.length > cfg.shockRule.$2) {
      _shockPvt.removeFirst();
    }
    final started = _shock.step(positive);
    if (!_shock.active) _shockAlerted = false;
    // with ownBeatCheck off no episode is held: an alert when it starts
    if (started) {
      _shockAlerted = true;
      final bpm = rateBpm ?? double.nan;
      final (name, read) = _vfvtName();
      const kind = 'VF/VT'; // vfvtNaming off
      out.add(
        Alert(t, kind, 'critical', 'shockable', vfvtDetail[kind]!, {
          'p_shockable': pShockable,
          'bpm': bpm.isFinite ? bpm : null,
          'shadow_name': name,
          'p_vt': read,
          'beats_guess': _vfvtGuess(t),
        }),
      );
    }
    return _emit(out);
  }

  /// _shock_alert_open: a VF/VT alert was sent and its episode is still
  /// open.
  bool _shockAlertOpen() => _shock.active && _shockAlerted;

  /// on_rhythm: one RhythmNet window ending at [t]; [probs] is (P(NSR),
  /// P(AF), P(OTHER)).
  List<Alert> onRhythm(
    double t,
    (double, double, double) probs, {
    bool usable = true,
    bool? leadOff,
  }) {
    final (pNsr, pAf, pOther) = probs;
    if (!usable || leadOff == true) {
      _af.step(false);
      return [];
    }
    _rhythmWindows++;
    final isAf = pAf >= cfg.afThreshold;
    if (isAf) _afWindows++;
    if (!isAf && pOther >= pyMax(pNsr, pAf)) _otherWindows++;
    final out = <Alert>[];
    if (_af.step(isAf)) {
      if (_shockAlertOpen() || _vtActive) {
        return []; // same event: VF/VT or WCT sent
      }
      if (t - _lastAfAlert >= cfg.afRealertS) {
        _lastAfAlert = t;
        out.add(
          Alert(
            t,
            'AF/AFL',
            'warning',
            'rhythm',
            'possible atrial fibrillation or flutter; '
                'a doctor should confirm on a 12-lead ECG',
            {'p_af': pAf},
          ),
        );
      }
    }
    return _emit(out);
  }

  /// on_rate: one rate-engine window ending at [t]. [leadOff]: true, false,
  /// or null if unknown. [complete]: no sample of the window is missing.
  ///
  /// With the beat check on (onBeatCheck called), its brady findings (and
  /// tachy ones with cfg.beatCheckTachy, absence ones with
  /// cfg.beatCheckPause) wait for the beat model's beats and are decided
  /// from a later call; an asystole among them is sent now. The returned
  /// alerts can then include those of earlier windows, each with its own t.
  /// The families that do not wait are decided now, as with the check off.
  /// Of [rate] only its findings are read. The gap search's withheld
  /// findings (_keep_withheld) are not ported: gap_search.GAP_SEARCH is off
  /// in munji-ai and the Dart RateReport carries no withheld.
  List<Alert> onRate(
    double t,
    RateReport? rate, {
    bool usable = true,
    bool? leadOff,
    bool complete = true,
  }) {
    _now = pyMax(_now, t);
    final notices = _rateNotices(t, usable, leadOff, complete);
    final found = _counted(rate, usable, leadOff, complete);
    // _analysed: window agreement only (rateVote, not ported)
    // _keep_withheld: not ported (no gap search here; the header says why)
    if (!_checking()) {
      return _emit([
        ...notices,
        ..._rateStep(t, found, rateFamilies.keys.toList()),
      ]);
    }
    final checked = _checkedFamilies();
    final out = [
      ...notices,
      ..._rateStep(t, found, [
        for (final f in rateFamilies.keys)
          if (!checked.contains(f)) f,
      ]),
    ];
    final late = [
      for (final f in found)
        if (checked.contains(f.family)) f,
    ];
    final asystole = late.any((f) => f.kind == 'asystole');
    if (asystole) out.addAll(_asystoleNow(t, late));
    _waiting.addLast(_Waiting(t, late, asystole));
    out.addAll(_release());
    _trim();
    return _emit(out);
  }

  /// _rate_notices: the technical side of a rate window, its counts and the
  /// poor-signal notice.
  List<Alert> _rateNotices(
    double t,
    bool usable,
    bool? leadOff,
    bool complete,
  ) {
    _rateWindows++;
    if (!complete) {
      _noDataWindows++;
    } else if (leadOff == true) {
      _leadOffWindows++;
    }
    final poor = complete && leadOff != true && !usable;
    if (poor) _poorSignalWindows++;
    if (complete && leadOff != true && usable) _rateWindowsAnalysed++;
    if (_poor.step(poor)) {
      return [
        Alert(
          t,
          'poor_signal',
          'info',
          'device',
          'the heart signal is unclear; heart-rate, AF, WCT and SVT alerts '
              'are paused until it clears; press the patch on and keep still',
          {'audience': 'patient'},
        ),
      ];
    }
    return [];
  }

  /// _counted: the window's findings that count, rate findings in
  /// gate-accepted windows, absence findings with the leads on (the gate
  /// when unknown), nothing when the leads are off or samples are missing.
  List<Finding> _counted(
    RateReport? rate,
    bool usable,
    bool? leadOff,
    bool complete,
  ) => _counting(rate?.findings ?? const [], usable, leadOff, complete);

  /// _counting: those of these findings that count, by _counted's rule.
  List<Finding> _counting(
    List<Finding> findings,
    bool usable,
    bool? leadOff,
    bool complete,
  ) {
    if (!complete || leadOff == true) return [];
    final out = <Finding>[];
    for (final f in findings) {
      final counts = f.basis == 'rate'
          ? usable
          : (leadOff == false || (leadOff == null && usable));
      if (!counts) continue;
      if (cfg.ventricularHold.contains(f.family) && ventricularActivity()) {
        continue;
      }
      out.add(f);
    }
    return out;
  }

  /// _rate_step: one window's counted findings for these [families]: the
  /// report counts, then each family's episode. [delay]: seconds after [t]
  /// that the window is decided, for a window that waited for the beat
  /// check. (Its analysed, for window agreement: not ported.)
  List<Alert> _rateStep(
    double t,
    List<Finding> found,
    List<String> families, {
    double? delay,
  }) {
    final worst = <String, Finding>{}; // the most urgent finding sent
    final graded = <String, Finding>{}; // the most severe report-only one
    for (final f in found) {
      if (!families.contains(f.family)) continue;
      if (f.notify.isNotEmpty) {
        final cur = worst[f.family];
        if (cur == null ||
            notifyLevels.indexOf(f.notify) > notifyLevels.indexOf(cur.notify)) {
          worst[f.family] = f;
        }
      } else {
        final cur = graded[f.family];
        if (cur == null ||
            severityOrder.indexOf(f.severity) >
                severityOrder.indexOf(cur.severity)) {
          graded[f.family] = f;
        }
      }
    }

    for (final MapEntry(key: family, value: f) in graded.entries) {
      final bySev = _rateReportWindows.putIfAbsent(family, () => {});
      bySev[f.severity] = (bySev[f.severity] ?? 0) + 1;
    }

    final out = <Alert>[];
    for (final family in rateFamilies.keys) {
      if (!families.contains(family)) continue;
      final f = worst[family];
      final alerting = f != null;
      final ep = _rateEpisode(family);
      // window agreement (cfg.rateVote): not ported
      final started = ep.step(alerting);
      if (!ep.active) {
        _rateLevel.remove(family);
        _rateSent.remove(family); // a new episode starts with nothing sent
        continue;
      }
      final level = _rateLevel[family];
      final escalated =
          alerting &&
          level != null &&
          notifyLevels.indexOf(f.notify) > notifyLevels.indexOf(level);
      if (!(started || escalated)) continue;
      // started or escalated: this window has the finding
      final sent = f!;
      _rateLevel[family] = sent.notify;
      final severity = notifySeverity[sent.notify]!;
      if ((_shockAlertOpen() || _vtActive) && severity != 'critical') {
        continue;
      }
      if (delay != null &&
          family == 'absence' &&
          (sent.kind == 'asystole' || t <= _asysToldT)) {
        continue; // asystole was sent when its window came; a pause before it is old news
      }
      final ev = <String, Object?>{'value': sent.value, 'notify': sent.notify};
      if (delay != null) ev['delay_s'] = delay;
      final prev = _rateSent[family];
      if (escalated && prev != null) {
        ev['replaces'] = {'t': prev.$1, 'kind': prev.$2};
      }
      _rateSent[family] = (t, sent.kind);
      out.add(Alert(t, sent.kind, severity, 'rate', sent.detail, ev));
    }
    return out;
  }

  /// _rate_episode: the family's episode, by config.CONFIRMATION.
  _Episode _rateEpisode(String family) => _rate.putIfAbsent(
    family,
    () => _Episode(confirmation[rateFamilies[family]]!, cfg.rateEpisodeEnd),
  );

  /// ventricular_activity: ShockableNet saw danger recently, its alert is
  /// still open, or a WCT episode is open.
  bool ventricularActivity() =>
      _shockAlertOpen() || _shockRecent.any((p) => p) || _vtActive;

  // rate check by the beat model -------------------------------------------

  /// on_beat_check: the beat model's beats for the rate check, one
  /// BeatUpdate per beat window, in order, and one at the end of a session.
  /// Turns the check on, then decides every waiting window whose beats are
  /// now final.
  List<Alert> onBeatCheck(BeatUpdate update) {
    if (!cfg.beatCheck) return [];
    _bcOn = true;
    _now = pyMax(_now, update.t);
    _bcBeats.addAll(update.beats);
    for (final (a, b) in update.spans) {
      _addSpan(a, b);
    }
    _bcFinal = math.max(_bcFinal, update.finalBefore);
    final out = _release();
    _trim();
    return _emit(out);
  }

  /// flush: the end of a session; decide every window still waiting, with
  /// the check where its beats are final and cover it (call after the last
  /// onBeatCheck).
  List<Alert> flush() => _emit(_release(flush: true));

  bool _checking() => cfg.beatCheck && _bcOn;

  /// _checked_families: the families the beat check holds back, in
  /// rateFamilies' order: absence with cfg.beatCheckPause, checkedFamilies,
  /// and tachy with cfg.beatCheckTachy.
  List<String> _checkedFamilies() => [
    if (cfg.beatCheckPause) ...pauseChecked,
    ...checkedFamilies,
    if (cfg.beatCheckTachy) ...tachyChecked,
  ];

  /// _asystole_now: send this window's asystole now, unless the absence
  /// episode is sure to be open with asystole already told.
  List<Alert> _asystoleNow(double t, List<Finding> late) {
    if (_asystoleTold()) return [];
    final f = late.firstWhere((f) => f.kind == 'asystole');
    _asysToldT = t;
    final ev = <String, Object?>{
      'value': f.value,
      'notify': f.notify,
      'delay_s': 0.0,
    };
    final prev = _absenceSentOpen();
    if (prev != null) ev['replaces'] = {'t': prev.$1, 'kind': prev.$2};
    // An asystole is the top of its family: nothing escalates past it, so it
    // is not kept in _rateSent.
    return [Alert(t, f.kind, notifySeverity[f.notify]!, 'rate', f.detail, ev)];
  }

  /// _absence_sent_open: (t, kind) of the alert the absence episode sent, if
  /// that episode is sure to be still open; else null. Sure: run on from the
  /// decided windows over the waiting ones with each waiting pause counted as
  /// no finding (as _asystoleTold), the case in which the episode is likeliest
  /// to end, it stays open. When it is not sure, the asystole names nothing:
  /// the phone keeps both alerts (task 9: only the decision layer says that
  /// two alerts are one event, and only when it knows).
  (double, String)? _absenceSentOpen() {
    final prev = _rateSent['absence'];
    final sim = _rateEpisode('absence').copy();
    if (prev == null || !sim.active) return null;
    for (final w in _waiting) {
      sim.step(w.asystole);
      if (!sim.active) return null;
    }
    return prev;
  }

  /// _asystole_told: the absence episode is open, with asystole told,
  /// whatever the check does to the waiting windows: their episode run on
  /// from the decided windows with each waiting pause counted as no finding
  /// (an asystole is never held), the case in which the episode is likeliest
  /// to end.
  bool _asystoleTold() {
    final sim = _rateEpisode('absence').copy();
    var told = sim.active && _rateLevel['absence'] == 'emergent';
    for (final w in _waiting) {
      sim.step(w.asystole);
      told = sim.active && (told || w.asystole);
    }
    return told;
  }

  /// _release: decide the waiting windows, oldest first, whose beats are
  /// final (or that waited too long, or all at [flush]).
  List<Alert> _release({bool flush = false}) {
    final win = pyRound(rulesWindowSec * targetFs);
    final out = <Alert>[];
    while (_waiting.isNotEmpty) {
      final w = _waiting.first;
      final end = pyRound(w.t * targetFs);
      final isFinal = _bcFinal >= end;
      if (!(isFinal || flush || _now - w.t >= cfg.beatCheckMaxWait)) break;
      _waiting.removeFirst();
      var found = w.found;
      if (isFinal && _covered(end - win, end)) {
        final lo = bisectLeft(_bcBeats, end - win);
        final hi = bisectLeft(_bcBeats, end);
        final (kept, held) = checkFindings(
          found,
          reportFromBeats(_bcBeats.sublist(lo, hi), end - win, end),
          tachy: cfg.beatCheckTachy,
          pause: cfg.beatCheckPause,
        );
        found = kept;
        _count('checked', true);
        _count('held_brady', held.any((f) => f.family == 'brady'));
        _count('held_pause', held.any((f) => f.kind == 'pause'));
        _count('held_tachy', held.any((f) => f.family == 'tachy'));
      } else {
        _count('unchecked', true);
      }
      out.addAll(
        _rateStep(
          w.t,
          found,
          _checkedFamilies(),
          delay: pyRoundTo(_now - w.t, 3),
        ),
      );
    }
    return out;
  }

  void _count(String key, bool yes) {
    if (yes) _beatCheckCounts[key] = _beatCheckCounts[key]! + 1;
  }

  /// _covered: every sample in [a, b) is inside a beat window the beat model
  /// analysed.
  bool _covered(int a, int b) => _bcSpans.any((s) => s.$1 <= a && s.$2 >= b);

  /// _add_span: the span joins the others, overlapping and touching ones
  /// merged.
  void _addSpan(int a, int b) {
    final spans = [..._bcSpans, (a, b)]
      ..sort((x, y) => x.$1 != y.$1 ? x.$1 - y.$1 : x.$2 - y.$2);
    final merged = <(int, int)>[];
    for (final (s, e) in spans) {
      if (merged.isNotEmpty && s <= merged.last.$2) {
        merged.last = (merged.last.$1, math.max(merged.last.$2, e));
      } else {
        merged.add((s, e));
      }
    }
    _bcSpans = merged;
  }

  /// _trim: forget beats and spans no waiting or future rate window can need
  /// (with one more wait's worth kept, in case rate windows lag).
  void _trim() {
    final oldest = _waiting.isNotEmpty ? pyMin(_waiting.first.t, _now) : _now;
    if (!oldest.isFinite) return;
    final keep = pyRound(
      (oldest - cfg.beatCheckMaxWait - rulesWindowSec) * targetFs,
    );
    _bcBeats.removeRange(0, bisectLeft(_bcBeats, keep));
    _bcSpans = [
      for (final s in _bcSpans)
        if (s.$2 > keep) s,
    ];
  }

  // beats ---------------------------------------------------------------

  /// on_beats: one beat-model window ending at [t]; [beats] (time s, "N",
  /// "PAC" or "PVC"). [usable]: the gate passed this window at the
  /// morphology line (config.GATE_MIN_P["morphology"]).
  List<Alert> onBeats(
    double t,
    List<(double, String)> beats, {
    bool usable = true,
  }) {
    _lastBeatsCall = t;
    _beatWindows++;
    if (usable) _beatWindowsAnalysed++;
    // sorted(): by time, then by class name, as Python's tuple order
    final incoming = [...beats]
      ..sort((a, b) {
        final c = a.$1.compareTo(b.$1);
        return c != 0 ? c : a.$2.compareTo(b.$2);
      });
    for (final (bt, c) in incoming) {
      // for naming only
      if (bt > _lastRawT + beatDedupSec) {
        _raw.addLast((bt, c));
        _lastRawT = bt;
      }
    }
    while (_raw.isNotEmpty && _raw.first.$1 < t - 2 * vfvtNamingLookbackSec) {
      _raw.removeFirst();
    }

    if (!usable) {
      _breakBeats();
      return _emit(_vtStep(t, false));
    }

    for (final (bt, c) in incoming) {
      if (bt <= _lastBeatT + beatDedupSec || !_beatCounts.containsKey(c)) {
        continue;
      }
      _lastBeatT = bt;
      _coverageStart ??= bt;
      _addBeat(bt, c);
    }
    final keep = pyMax(pvcBurdenWindowSec, vtSustainedSec);
    while (_beats.isNotEmpty && _beats.first.$1 < _lastBeatT - keep) {
      _beats.removeFirst();
    }
    _updateHourBurden();
    return _emit(_vtCheck(t));
  }

  /// on_fast_narrow: events from the fast narrow tracker. [usable]: the gate
  /// accepted the window they belong to; [leadOff] as onRate. A "template"
  /// event is passed over (the app stores it) and not logged.
  List<Alert> onFastNarrow(
    List<FastNarrowEvent> events, {
    bool usable = true,
    bool? leadOff,
  }) {
    final out = <Alert>[];
    for (final e in events) {
      final kind = e.kind, t = e.t, info = Map<String, Object?>.of(e.info);
      if (kind != 'alert' && kind != 'report') {
        continue; // "template": the app stores it
      }
      final String outcome;
      if (cfg.ventricularHold.contains('fast_narrow') && _possibleVtOpen()) {
        outcome = 'held: ventricular';
      } else if (leadOff == true || !usable) {
        outcome = 'held: signal';
      } else if (kind == 'report') {
        outcome = 'entered';
      } else if (_baselineWide == true && _vtActive) {
        outcome = 'entered: WCT open'; // this WCT was already sent
      } else if (_baselineWide == true) {
        // by width a WCT: critical, even after a tachycardia warning; one
        // WCT alert per event
        outcome = 'sent: WCT (wide baseline)';
        _vtActive = true;
        _vtLastTrue = t;
        _vtSource = 'baseline';
        out.add(
          Alert(
            t,
            'WCT',
            'critical',
            'fast_narrow+baseline',
            'wide-complex tachycardia, possible VT: a sudden fast regular '
                'rhythm in a patient whose own beat is wide (bundle branch '
                'block or paced)',
            {
              for (final k in _fastNarrowEvidence) k: _num(info[k]),
              'baseline': 'wide',
              'p_wide': _num(_baselineP),
            },
          ),
        );
      } else if (_tachyTold()) {
        outcome = 'entered: rate alert open';
        _keepEcg(t, 'fast_narrow'); // same episode: keep its ECG
      } else {
        outcome = 'sent';
        out.add(
          Alert(
            t,
            'fast_narrow',
            'warning',
            'fast_narrow',
            'fast regular heartbeat with the usual beat shape (possible '
                'SVT); a doctor should confirm on an ECG',
            {for (final k in _fastNarrowEvidence) k: _num(info[k])},
          ),
        );
      }
      _fastNarrowLog.add((t: t, kind: kind, outcome: outcome, info: info));
    }
    return _emit(out);
  }

  /// set_baseline: the wide-baseline model's answer on this patch's
  /// template.
  void setBaseline(bool wide, [double? pWide]) {
    _baselineWide = wide;
    _baselineP = pWide;
  }

  /// on_patch_template: the patient's QRS size, peak to valley in mV, on a
  /// template the app has just made for this patch: at patch-on, and again
  /// after the patient moves the patch (a moved patch is a new patch-on).
  ///
  /// Under config.SMALL_QRS_MV the signal is small. The first small
  /// template asks the patient to move the patch ("small_signal", for the
  /// patient); when the next is small too, the caregiver is told once
  /// ("small_signal_persistent", for the caregiver). A template of normal
  /// size starts the count again. It turns no alert off. Null or not finite
  /// (no template yet): nothing.
  List<Alert> onPatchTemplate(double t, double? qrsMv) {
    if (qrsMv == null || !qrsMv.isFinite) return [];
    _patchQrsMv = qrsMv;
    if (qrsMv >= smallQrsMv) {
      _smallTries = 0;
      return [];
    }
    _smallTries++;
    final ev = <String, Object?>{
      'qrs_mv': pyRoundTo(qrsMv, 3),
      'limit_mv': smallQrsMv,
      'try': _smallTries,
    };
    if (_smallTries == 1) {
      return _emit([
        Alert(
          t,
          'small_signal',
          'info',
          'device',
          'the heartbeat signal is small; move the patch to its place and '
              'press it on firmly',
          {...ev, 'audience': 'patient'},
        ),
      ]);
    }
    if (_smallTries == smallQrsTries) {
      return _emit([
        Alert(
          t,
          'small_signal_persistent',
          'info',
          'device',
          'the heartbeat signal stays small; heart-rate alerts are less '
              'reliable for this patient',
          {...ev, 'audience': 'caregiver'},
        ),
      ]);
    }
    return [];
  }

  /// on_template_beats: the comparator's verdicts (time s, unlike,
  /// plausible) for the detector's beats in one window ending at [t].
  /// [usable]: the gate accepted the window; [leadOff] as onRate.
  List<Alert> onTemplateBeats(
    double t,
    List<(double, bool, bool)> beats, {
    bool usable = true,
    bool? leadOff,
  }) {
    if (!usable || leadOff == true) {
      _tb.clear();
      _tbCov = null;
      return _emit(_vtStep(t, false));
    }
    // sorted(): by time, then unlike, then plausible (false first)
    int b(bool v) => v ? 1 : 0;
    final incoming = [...beats]
      ..sort((x, y) {
        var c = x.$1.compareTo(y.$1);
        if (c == 0) c = b(x.$2) - b(y.$2);
        return c != 0 ? c : b(x.$3) - b(y.$3);
      });
    for (final (bt, un, pl) in incoming) {
      if (bt <= _tbLast + beatDedupSec) continue;
      _tbLast = bt;
      _tbCov ??= bt;
      _tb.addLast((bt, un, pl));
    }
    while (_tb.isNotEmpty && _tb.first.$1 < _tbLast - vtSustainedSec - 5.0) {
      _tb.removeFirst();
    }
    return _emit(_templateVtCheck(t));
  }

  List<Alert> _templateVtCheck(double t) {
    final cov = _tbCov;
    if (cov == null || _tb.isEmpty) return _vtStep(t, false);
    final ref = _tb.last.$1;
    final lo = ref - vtSustainedSec;
    if (cov > lo + 60.0 / vtMinBpm) {
      return _vtStep(ref, false); // not 30 s of usable beats yet
    }
    final win = [
      for (final b in _tb)
        if (b.$1 >= lo) b,
    ];
    final span = win.length > 1 ? win.last.$1 - win.first.$1 : 0.0;
    if (span < vtSustainedSec - 60.0 / vtMinBpm) return _vtStep(ref, false);
    final n = win.length;
    final bpm = 60.0 * (n - 1) / span;
    final sized = win.where((b) => b.$3).length / n;
    final share = win.where((b) => b.$2 && b.$3).length / n;
    final ok =
        bpm > vtMinBpm &&
        sized >= vtSustainedPvcFraction &&
        share >= vtSustainedPvcFraction;
    return _vtStep(ref, ok, share, bpm, 'template');
  }

  /// _possible_vt_open: ShockableNet saw danger, or a WCT episode is open
  /// that is not the tracker's own (wide baseline): then the tracker's
  /// events are held.
  bool _possibleVtOpen() =>
      _shockAlertOpen() ||
      _shockRecent.any((p) => p) ||
      (_vtActive && _vtSource != 'baseline');

  /// _tachy_told: a sustained-tachycardia notification is open (sent,
  /// episode not over). One still waiting for the beat check
  /// (cfg.beatCheckTachy) is not: it may yet be held.
  bool _tachyTold() {
    final ep = _rate['tachy'];
    return ep != null && ep.active && _rateLevel.containsKey('tachy');
  }

  /// take_recording_requests: the recording requests not yet handed to the
  /// app.
  List<RecordingRequest> takeRecordingRequests() {
    final fresh = _recordingRequests.sublist(_recordingsTaken);
    _recordingsTaken = _recordingRequests.length;
    return fresh;
  }

  void _addBeat(double bt, String c) {
    _beats.addLast((bt, c));
    _beatCounts[c] = _beatCounts[c]! + 1;
    final day = _dailyBeats.putIfAbsent(
      _pyFloorDiv(bt, pvcBurdenDailySec),
      () => [0, 0],
    );
    day[0] += 1;
    day[1] += c == 'PVC' ? 1 : 0;
    if (c == 'PVC') {
      _run.add(bt);
    } else {
      _closeRun();
    }
    if (c == 'PAC') _example('PAC', bt, bt);
    _patternStep(c);
  }

  void _closeRun() {
    final run = _run;
    _run = [];
    if (run.length == 1) {
      _example('PVC', run[0], run[0]);
    } else if (run.length == 2) {
      _runs['couplets'] = _runs['couplets']! + 1;
      _example('couplet', run.first, run.last);
    } else if (run.length == 3) {
      _runs['triplets'] = _runs['triplets']! + 1;
      _example('triplet', run.first, run.last);
    }
    if (run.length < vtMinBeats) return;
    final dur = run.last - run.first;
    final bpm = dur > 0 ? 60.0 * (run.length - 1) / dur : double.infinity;
    if (bpm <= vtMinBpm) return;
    final r = (start: run.first, end: run.last, beats: run.length, bpm: bpm);
    if (dur < vtSustainedSec) {
      _nsvt.add(r);
      _example('NSVT', run.first, run.last);
    } else {
      _longRuns.add(r);
    }
  }

  void _patternStep(String c) {
    if (c == 'PVC') {
      // A unit is (N PVC) or (N N PVC). The first unit of a pattern may
      // follow any number of normal beats; the ones after it must keep the
      // exact spacing, or the pattern restarts from this unit.
      for (final (name, normals) in const [('bigeminy', 1), ('trigeminy', 2)]) {
        final cycles = _cycles[name]!;
        if (_sinceV == normals && cycles > 0) {
          _cycles[name] = cycles + 1;
        } else if (_sinceV >= normals) {
          _cycles[name] = 1;
        } else {
          _cycles[name] = 0;
        }
        if (_cycles[name] == ectopyPatternMinCycles) {
          _patterns[name] = _patterns[name]! + 1;
          // the beats of those cycles, this PVC last
          final k = (normals + 1) * ectopyPatternMinCycles;
          final first = _beats.length >= k
              ? _beats.elementAt(_beats.length - k).$1
              : _beats.first.$1;
          _example(name, first, _beats.last.$1);
        }
      }
      _sinceV = 0;
    } else if (c == 'N') {
      _sinceV += 1;
    } else {
      // a PAC breaks the alternation
      _sinceV = 0;
      _cycles.updateAll((_, _) => 0);
    }
  }

  /// _break_beats: a gap; close what was seen, start runs and patterns
  /// afresh.
  void _breakBeats() {
    _closeRun();
    _sinceV = 0;
    _cycles.updateAll((_, _) => 0);
    _coverageStart = null;
  }

  void _updateHourBurden() {
    if (_beats.isEmpty) return;
    final end = _lastBeatT;
    final lo = end - pvcBurdenWindowSec;
    var n = 0, pvc = 0;
    for (final (bt, c) in _beats) {
      if (bt > lo) {
        n++;
        if (c == 'PVC') pvc++;
      }
    }
    // a full hour of beats (within a minute), and enough of them
    if (n < pvcBurdenMinBeats ||
        end - _beats.first.$1 < pvcBurdenWindowSec - 60) {
      return;
    }
    final burden = pvc / n;
    final peak = _peakHourBurden;
    if (peak == null || burden > peak.burden) {
      _peakHourBurden = (t: end, burden: burden, beats: n);
    }
  }

  List<Alert> _vtCheck(double t) {
    final cov = _coverageStart;
    if (cov == null || _beats.isEmpty) return _vtStep(t, false);
    final ref = _lastBeatT;
    final lo = ref - vtSustainedSec;
    if (cov > lo + 60.0 / vtMinBpm) {
      return _vtStep(ref, false); // not 30 s of usable beats yet
    }
    final win = [
      for (final b in _beats)
        if (b.$1 >= lo) b,
    ];
    final span = win.length > 1 ? win.last.$1 - win.first.$1 : 0.0;
    if (span < vtSustainedSec - 60.0 / vtMinBpm) return _vtStep(ref, false);
    final frac = win.where((b) => b.$2 == 'PVC').length / win.length;
    final bpm = 60.0 * (win.length - 1) / span;
    final ok = frac >= vtSustainedPvcFraction && bpm > vtMinBpm;
    return _vtStep(ref, ok, frac, bpm);
  }

  List<Alert> _vtStep(
    double t,
    bool ok, [
    double? frac,
    double? bpm,
    String source = 'beats',
  ]) {
    final out = <Alert>[];
    if (ok) {
      if (!_vtActive) {
        _vtActive = true;
        _vtSource = source;
        if (!_shockAlertOpen()) {
          // rule: one alert per event
          if (source == 'template') {
            out.add(
              Alert(
                t,
                'WCT',
                'critical',
                'template',
                'wide-complex tachycardia, possible VT: beats unlike '
                    "the patient's own, over 100 bpm, held for 30 s",
                {'unlike_share': frac, 'bpm': bpm},
              ),
            );
          } else {
            out.add(
              Alert(
                t,
                'WCT',
                'critical',
                'beats',
                'wide-complex tachycardia, possible VT: '
                    'ventricular beats held for 30 s',
                {'pvc_fraction': frac, 'bpm': bpm},
              ),
            );
          }
        }
      }
      _vtLastTrue = t;
    } else if (_vtActive && t - _vtLastTrue > vtSustainedSec) {
      _vtActive = false;
    }
    return out;
  }

  /// _vfvt_guess: the beat rule, VT / VF / VF/VT from the beats of the last
  /// few seconds. Evidence only ("beats_guess"); the namer gives the name.
  String _vfvtGuess(double t) {
    const lb = vfvtNamingLookbackSec;
    if (_lastBeatsCall < t - lb) return 'VF/VT'; // no beat-model output for it
    final recent = [
      for (final (bt, c) in _raw)
        if (t - lb <= bt && bt <= t) c,
    ];
    if (recent.isEmpty) return 'VF';
    var run = 0, best = 0;
    for (final c in recent) {
      run = c == 'PVC' ? run + 1 : 0;
      best = math.max(best, run);
    }
    return best >= vtMinBeats ? 'VT' : 'VF/VT';
  }

  /// _example: the first finding of this kind each day, one example strip
  /// for the doctor's report.
  void _example(String kind, double first, double last) {
    if (!_examplesKept.add((_pyFloorDiv(first, pvcBurdenDailySec), kind))) {
      return;
    }
    final start = first - exampleStripLeadSec;
    final end = start + exampleStripSec;
    _recordingRequests.add(RecordingRequest(last, start, end, 'example:$kind'));
    _ectopyExamples.add((
      kind: kind,
      firstBeat: first,
      lastBeat: last,
      start: start,
      end: end,
    ));
  }

  /// _vfvt_name: the namer's name for the alert being raised, and the P(VT)
  /// it read (the positive windows that confirmed it; the alert is named
  /// only when all of them agree).
  (String, List<double?>) _vfvtName() {
    final (lo, hi) = cfg.vfvtZone;
    final n = _shock.recent.length;
    final pvt = _shockPvt.toList();
    final read = n > 0
        ? [for (final p in pvt.sublist(math.max(0, pvt.length - n))) ?p]
        : <double>[];
    final names = {
      for (final p in read)
        p >= hi
            ? 'VT'
            : p <= lo
            ? 'VF'
            : 'VF/VT',
    };
    final name = names.length == 1 ? names.single : 'VF/VT';
    return (name, [for (final p in read) p.isFinite ? p : null]);
  }

  /// _emit: an alert of a RECORD_ON kind keeps the ECG around it (its
  /// evidence save_ecg); then who is told. A cardiac alert reaches the
  /// patient with a symptom question and the caregiver by its route
  /// (config.ASK_PATIENT_FIRST); a device notice names its own audience
  /// instead.
  List<Alert> _emit(List<Alert> out) {
    for (final a in out) {
      if (recordOn.contains(a.kind)) {
        final req = _keepEcg(a.t, a.kind, a.evidence['shadow_name'] as String?);
        a.evidence['save_ecg'] = {'start': req.start, 'end': req.end};
      }
      if (a.source != 'device') {
        a.evidence['caregiver'] = askPatientFirst.contains(a.kind)
            ? 'ask_patient_first'
            : 'now';
        a.evidence['advice'] = 'symptoms';
      }
    }
    _alerts.addAll(out);
    return out;
  }

  /// _keep_ecg: keep the ECG from ECG_SAVE_BEFORE_SEC before [t] to
  /// ECG_SAVE_AFTER_SEC after it.
  RecordingRequest _keepEcg(double t, String reason, [String? shadowName]) {
    final req = RecordingRequest(
      t,
      t - ecgSaveBeforeSec,
      t + ecgSaveAfterSec,
      reason,
      shadowName,
    );
    _recordingRequests.add(req);
    return req;
  }

  // outputs ---------------------------------------------------------------

  /// report(), as munji-ai's export/app_golden.py plain gives it, so
  /// jsonEncode takes it: String keys (a day as its number), lists for
  /// tuples and records, null for a number that is not finite.
  Map<String, Object?> report() {
    final n = _rhythmWindows;
    return _plain({
      'rhythm_windows': n,
      'af_windows': _afWindows,
      'af_burden': n != 0 ? _afWindows / n : 0.0,
      'af_minutes': _afWindows * rhythmStrideSec / 60.0,
      'other_windows': _otherWindows,
      'rate_report_windows': rateReportWindows,
      'no_data_windows': _noDataWindows,
      'lead_off_windows': _leadOffWindows,
      'poor_signal_windows': _poorSignalWindows,
      'beats': Map.of(_beatCounts),
      'pac_count': _beatCounts['PAC'],
      'pvc_burden': _burdenReport(),
      'nsvt': _nsvt.length,
      'couplets': _runs['couplets'],
      'triplets': _runs['triplets'],
      'baseline_wide': _baselineWide,
      'patch_qrs_mv': _patchQrsMv,
      'small_signal': _patchQrsMv != null && _patchQrsMv! < smallQrsMv,
      'nsvt_runs': [for (final r in _nsvt) _runRow(r)],
      'long_vt_runs': [for (final r in _longRuns) _runRow(r)],
      'bigeminy_episodes': _patterns['bigeminy'],
      'trigeminy_episodes': _patterns['trigeminy'],
      'ectopy_examples': [
        for (final e in _ectopyExamples)
          {
            'kind': e.kind,
            'first_beat': e.firstBeat,
            'last_beat': e.lastBeat,
            'start': e.start,
            'end': e.end,
          },
      ],
      'analysis_hours': _analysisHours(),
      'recording_requests': [
        for (final r in _recordingRequests)
          [r.t, r.start, r.end, r.reason, r.shadowName],
      ],
      'fast_narrow': _fastNarrowReport(),
      // the own-beat check (cfg.ownBeatCheck), off: nothing held
      'vfvt_held': <Object?>[],
      // the gap search, not ported (the header says why)
      'gap_search_withheld': <Object?>[],
      'beat_check': {..._beatCheckCounts, 'waiting': _waiting.length},
      // window agreement (cfg.rateVote), off: no rule, and its counts
      // for decision_layer.py VOTED_FAMILIES at 0
      'rate_vote': {
        'rule': null,
        'held': {'absence': 0, 'brady': 0},
        'unsure': {'absence': 0, 'brady': 0},
      },
      'alerts': [
        for (final a in _alerts) [a.t, a.kind, a.severity],
      ],
    }) as Map<String, Object?>;
  }

  /// _fast_narrow_report: for the doctor, every alert sent and every entry,
  /// with its numbers, and how many events were held.
  Map<String, Object?> _fastNarrowReport() {
    final log = _fastNarrowLog;
    return {
      'alerts': [
        for (final e in log)
          if (e.kind == 'alert' && e.outcome == 'sent') [e.t, e.info],
      ],
      'wct_wide_baseline': [
        for (final e in log)
          if (e.outcome == 'sent: WCT (wide baseline)') [e.t, e.info],
      ],
      'entries': [
        for (final e in log)
          if (e.outcome.startsWith('entered')) [e.t, e.info],
      ],
      'held': log.where((e) => e.outcome.startsWith('held')).length,
    };
  }

  /// _burden_report: the PVC burden of each day of PVC_BURDEN_MIN_BEATS
  /// beats or more, and of the peak hour, each with its tier.
  Map<String, Object?> _burdenReport() {
    String tier(double b) {
      final names = [
        for (final MapEntry(:key, :value) in pvcBurden.entries)
          if (b >= value) key,
      ];
      return names.isNotEmpty ? names.last : '';
    }

    final daily = <int, Object?>{};
    for (final day in _dailyBeats.keys.toList()..sort()) {
      final [n, v] = _dailyBeats[day]!;
      if (n >= pvcBurdenMinBeats) {
        daily[day] = {
          'beats': n,
          'pvc': v,
          'burden': v / n,
          'tier': tier(v / n),
        };
      }
    }
    final peak = _peakHourBurden;
    return {
      'peak_hour': peak == null
          ? null
          : {
              't': peak.t,
              'burden': peak.burden,
              'beats': peak.beats,
              'tier': tier(peak.burden),
            },
      'daily': daily,
    };
  }

  /// _analysis_hours: hours of signal. Each rate window adds one stride
  /// (2.5 s), each beat window one beat stride (10 s).
  Map<String, Object?> _analysisHours() {
    const r = rulesStrideSec / 3600.0, b = beatStrideSec / 3600.0;
    return {
      'rate': {
        'monitored': _rateWindows * r,
        'analysed': _rateWindowsAnalysed * r,
        'poor_signal': _poorSignalWindows * r,
        'lead_off': _leadOffWindows * r,
        'no_data': _noDataWindows * r,
      },
      'beats': {
        'analysed': _beatWindowsAnalysed * b,
        'poor_signal': (_beatWindows - _beatWindowsAnalysed) * b,
      },
    };
  }
}

/// decision_layer.py RecordingRequest: keep the ECG from [start] to [end]
/// (seconds); the app does the saving.
class RecordingRequest {
  const RecordingRequest(
    this.t,
    this.start,
    this.end,
    this.reason, [
    this.shadowName,
  ]);

  final double t;
  final double start;
  final double end;
  final String reason;
  final String? shadowName;
}

/// fast_narrow_log's (t, kind, outcome, info).
typedef FastNarrowLogEntry = ({
  double t,
  String kind,
  String outcome,
  Map<String, Object?> info,
});

/// The tracker's numbers an alert of onFastNarrow carries, in order.
const List<String> _fastNarrowEvidence = [
  'bpm',
  'onset_drop',
  'rate_before',
  'regular_ms',
  'lorenz',
  'share',
];

/// decision_layer.py _num: a plain float for the alert's evidence; null for
/// NaN or missing.
double? _num(Object? v) {
  if (v is! num) return null;
  final f = v.toDouble();
  return f.isFinite ? f : null;
}

/// nsvt_runs' and long_vt_runs' (start, end, beats, bpm).
List<Object?> _runRow(VtRun r) => [r.start, r.end, r.beats, r.bpm];

/// export/app_golden.py plain: maps with String keys, lists, and null for a
/// number that is not finite (JSON has no NaN).
Object? _plain(Object? v) => switch (v) {
  Map() => {
    for (final MapEntry(:key, :value) in v.entries) '$key': _plain(value),
  },
  List() => [for (final u in v) _plain(u)],
  double() when !v.isFinite => null,
  _ => v,
};

/// decision_layer.py _probability: p as a probability, or NaN when missing
/// or outside 0 to 1 (no name).
double _probability(double? p) =>
    p != null && p >= 0.0 && p <= 1.0 ? p : double.nan;

/// Python's int(a // b) of two floats, as CPython's float floor division
/// works it out (fmod, then the quotient rounded).
int _pyFloorDiv(double a, double b) {
  final mod = a.remainder(b);
  var div = (a - mod) / b;
  if (mod != 0 && (b < 0) != (mod < 0)) div -= 1.0;
  if (div == 0) return 0;
  var floor = div.floorToDouble();
  if (div - floor > 0.5) floor += 1.0;
  return floor.toInt();
}

/// config.PVC_BURDEN_WINDOW_SEC: the PVC burden is read over an hour, the
/// shortest period not dominated by a single run.
const double pvcBurdenWindowSec = 3600.0;

/// config.PVC_BURDEN_DAILY_SEC: and per day, the figure the literature and a
/// clinician use.
const double pvcBurdenDailySec = 86400.0;

/// config.PVC_BURDEN_MIN_BEATS: below this many beats the percentage is
/// noise.
const int pvcBurdenMinBeats = 200;

/// config.VT_MIN_BEATS: three or more consecutive ventricular beats over
/// VT_MIN_BPM are a run of VT.
const int vtMinBeats = 3;

/// config.VT_MIN_BPM: strictly above.
const double vtMinBpm = 100.0;

/// config.VT_SUSTAINED_SEC: sustained VT lasts more than 30 s,
/// nonsustained ends on its own before.
const double vtSustainedSec = 30.0;

/// config.VT_SUSTAINED_PVC_FRACTION: of the beats of the last 30 s, ventricular
/// (tolerates about one missed PVC in five: eval/vt_run_simulation.py).
const double vtSustainedPvcFraction = 0.80;

/// config.ECTOPY_PATTERN_MIN_CYCLES: bigeminy and trigeminy from three
/// repeated cycles (a detection convention of arrhythmia-analysis software).
const int ectopyPatternMinCycles = 3;

/// config.VFVT_NAMING_LOOKBACK_SEC: the beat rule's look-back (beats_guess).
const double vfvtNamingLookbackSec = 10.0;

/// config.EXAMPLE_STRIP_SEC: an example strip is 10 s, a standard 12-lead
/// ECG's rhythm strip. Ours.
const double exampleStripSec = 10.0;

/// config.EXAMPLE_STRIP_LEAD_SEC: starting 2 s before the finding's first
/// beat, so its onset shows. Ours.
const double exampleStripLeadSec = 2.0;

/// decision_layer.py RECORD_ON: alerts that ask for the ECG around them to
/// be kept.
const List<String> recordOn = [
  'VF/VT',
  'VF',
  'VT',
  'asystole',
  'profound_bradycardia',
  'WCT',
  'fast_narrow',
];

/// config.ECG_SAVE_BEFORE_SEC: the ECG kept before an alert.
const double ecgSaveBeforeSec = 30.0;

/// config.ECG_SAVE_AFTER_SEC: the ECG kept after an alert.
const double ecgSaveAfterSec = 30.0;

/// config.SMALL_QRS_MV: a QRS under it is small (Philips: QRS amplitude
/// greater than 0.5 mV; EC13: rate meters count QRS of 0.5 to 5 mV).
const double smallQrsMv = 0.5;

/// config.SMALL_QRS_TRIES: small templates in a row before the caregiver is
/// told.
const int smallQrsTries = 2;

/// config.PVC_BURDEN: the PVC burden's tiers, the lowest first.
const Map<String, double> pvcBurden = {
  'info': 0.05,
  'warning': 0.10,
  'critical': 0.15,
};

/// config.WINDOW_STRIDE_SEC["rhythm"]: a RhythmNet window every 15 s.
const double rhythmStrideSec = 15.0;

/// config.RULES_STRIDE_SEC: a rate window every 2.5 s.
const double rulesStrideSec = 2.5;

/// config.CONFIRMATION: (n, m), n positive windows of the last m, per rule.
/// The rate rules carry their own persistence (beats held, or the gap), so
/// one window is confirmed: (1, 1).
const Map<String, (int, int)> confirmation = {
  'vf': (4, 6),
  'asystole': (1, 1),
  'extreme_brady': (1, 1),
  'extreme_tachy': (1, 1),
  'af': (4, 6),
  'fast_narrow': (1, 1),
};

/// config.RULES_WINDOW_SEC: the rate engine's window (40 s holds a 30 s
/// sustained run whole).
const double rulesWindowSec = 40.0;

/// decision_layer.py NOTIFY_SEVERITY: notification level -> alert severity.
const Map<String, String> notifySeverity = {
  'urgent': 'warning',
  'emergent': 'critical',
};

/// decision_layer.py RATE_FAMILIES: rate family -> its config.CONFIRMATION
/// entry, in the order the families are decided.
const Map<String, String> rateFamilies = {
  'absence': 'asystole',
  'brady': 'extreme_brady',
  'tachy': 'extreme_tachy',
  'fast_narrow': 'fast_narrow',
};

/// decision_layer.py PAUSE_CHECKED: the absence family waits for the beat
/// check with DecisionConfig.beatCheckPause (config.BEAT_CHECK_PAUSE, off).
const List<String> pauseChecked = ['absence'];

/// decision_layer.py CHECKED_FAMILIES: the families the beat check holds
/// back.
const List<String> checkedFamilies = ['brady'];

/// decision_layer.py TACHY_CHECKED: the tachy family waits for it with
/// DecisionConfig.beatCheckTachy (config.BEAT_CHECK_TACHY).
const List<String> tachyChecked = ['tachy'];

/// config.ASK_PATIENT_FIRST: the alerts whose caregiver route is
/// "ask_patient_first"; any other goes "now".
const List<String> askPatientFirst = [
  'pause',
  'sustained_bradycardia',
  'sustained_tachycardia',
  'AF/AFL',
  'fast_narrow',
];

/// decision_layer.py CHECK_PATCH_DETAIL: what check_patch tells the person,
/// by cause.
const Map<GapCause, String> checkPatchDetail = {
  GapCause.patch: 'the patch seems detached; press it back on',
  GapCause.bluetooth: 'the phone lost the patch; bring the phone closer',
};

/// decision_layer.py CHECK_PATCH_AUDIENCE: who gets check_patch, the patient
/// and the caregiver, the same app notification at once.
const String checkPatchAudience = 'patient_and_caregiver';

/// decision_layer.py VFVT_DETAIL: what each name of a ShockableNet alert
/// tells the person.
const Map<String, String> vfvtDetail = {
  'VF/VT':
      'life-threatening ventricular rhythm: ventricular fibrillation or '
      'tachycardia',
  'VF': 'life-threatening ventricular rhythm: ventricular fibrillation',
  'VT': 'life-threatening ventricular rhythm: ventricular tachycardia',
};
