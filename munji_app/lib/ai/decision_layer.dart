import 'dart:collection';
import 'dart:math' as math;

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
//
// Not here yet:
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
// - Part 8-3: on_beats and on_template_beats; _vt_active (a WCT episode is
//   open), false until then; the VF/VT alert's evidence beats_guess
//   (_vfvt_guess, from on_beats' beats).
// - Part 8-4: on_fast_narrow, on_patch_template and set_baseline; the
//   recording requests (RECORD_ON, _keep_ecg; an alert's evidence save_ecg),
//   the findings the gap search withheld (_keep_withheld,
//   gap_search_withheld; a rate report's withheld is not read) and
//   report().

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

/// decision_layer.py DecisionLayer, parts 8-1 and 8-2 (the comment at the
/// top of this file).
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

  /// A WCT episode is open: part 8-3; false until then.
  final bool _vtActive = false;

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
  /// Of [rate] only its findings are read (its withheld: part 8-4).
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
    // _keep_withheld: part 8-4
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
    return [
      Alert(t, f.kind, notifySeverity[f.notify]!, 'rate', f.detail, {
        'value': f.value,
        'notify': f.notify,
        'delay_s': 0.0,
      }),
    ];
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

  /// _emit: who is told. A cardiac alert reaches the patient with a symptom
  /// question and the caregiver by its route (config.ASK_PATIENT_FIRST); a
  /// device notice names its own audience instead. The ECG kept around an
  /// alert (RECORD_ON, _keep_ecg): part 8-4.
  List<Alert> _emit(List<Alert> out) {
    for (final a in out) {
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
}

/// decision_layer.py _probability: p as a probability, or NaN when missing
/// or outside 0 to 1 (no name).
double _probability(double? p) =>
    p != null && p >= 0.0 && p <= 1.0 ? p : double.nan;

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
