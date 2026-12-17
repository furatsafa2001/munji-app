import 'dart:collection';
import 'dart:math' as math;

import 'packet_stream.dart';

// The decision layer, munji_ai/decision/decision_layer.py of munji-ai: model
// scores in, the alerts a person sees out (its module docstring has every
// rule and where it comes from). munji-ai's code is the reference: where this
// file and it differ, this file is wrong.
//
// Part 8-1, here: DecisionConfig, Alert, _Episode (N of M, one alert per
// episode), and DecisionLayer's on_shockable (VF/VT and check_patch) and
// on_rhythm (AF/AFL), with _emit's route (who is told). Checked against
// exports/decision_golden_v2.json by test/ai_port/decision_port_test.dart.
//
// Not in this part:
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
// - Part 8-4: the recording requests (RECORD_ON, _keep_ecg; an alert's
//   evidence save_ecg) and report().
// - Part 8-3: _vt_active (a WCT episode is open): false until then.
// - The other inputs, not in this part: on_rate, on_beat_check, on_beats,
//   on_template_beats, on_patch_template, set_baseline, flush and
//   on_fast_narrow. With them, the state only they read: _shock_recent
//   (ventricular_activity, for on_fast_narrow) and the VF/VT alert's evidence
//   beats_guess (_vfvt_guess, from on_beats' beats).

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
  /// window agreement); config.RATE_VOTE is off.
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
}

/// decision_layer.py DecisionLayer, part 8-1 (the comment at the top of this
/// file).
class DecisionLayer {
  DecisionLayer([DecisionConfig? cfg])
    : this._(_supported(cfg ?? const DecisionConfig()));

  DecisionLayer._(this.cfg)
    : _shock = _Episode(cfg.shockRule, cfg.shockEpisodeEnd),
      _af = _Episode(cfg.afRule, cfg.afEpisodeEnd),
      _lead = _Episode(cfg.leadOffRule, cfg.shockEpisodeEnd);

  final DecisionConfig cfg;

  final _Episode _shock;

  /// P(VT) per window, null if negative (the last m).
  final ListQueue<double?> _shockPvt = ListQueue<double?>();

  /// This episode's alert was sent.
  bool _shockAlerted = false;

  final _Episode _af;
  final _Episode _lead;
  double _lastAfAlert = double.negativeInfinity;
  int _afWindows = 0;
  int _rhythmWindows = 0;
  int _otherWindows = 0;
  final List<Alert> _alerts = [];

  /// A WCT episode is open: part 8-3; false until then.
  final bool _vtActive = false;

  /// Every alert sent, in order.
  List<Alert> get alerts => UnmodifiableListView(_alerts);

  /// RhythmNet windows counted (usable, leads not off).
  int get rhythmWindows => _rhythmWindows;

  /// ... of them AF.
  int get afWindows => _afWindows;

  /// ... of them OTHER.
  int get otherWindows => _otherWindows;

  static DecisionConfig _supported(DecisionConfig c) {
    String? off;
    if (c.ownBeatCheck) {
      off = 'ownBeatCheck (config.OWN_BEAT_CHECK)';
    } else if (c.vfvtNaming) {
      off = 'vfvtNaming (config.VFVT_NAMING_ENABLED)';
    } else if (c.gateShockableOnQuality) {
      off = 'gateShockableOnQuality';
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
    if (!isAf && pOther >= _pyMax(pNsr, pAf)) _otherWindows++;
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

/// Python's max(a, b): b only when b > a, so a NaN gives what Python gives.
double _pyMax(double a, double b) => b > a ? b : a;

/// decision_layer.py _probability: p as a probability, or NaN when missing
/// or outside 0 to 1 (no name).
double _probability(double? p) =>
    p != null && p >= 0.0 && p <= 1.0 ? p : double.nan;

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
