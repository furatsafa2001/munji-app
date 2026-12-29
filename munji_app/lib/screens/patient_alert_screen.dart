import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../l10n/alert_strings.dart';
import '../services/alert_notifier.dart';
import '../services/alert_service.dart';
import '../services/sos_call.dart';
import '../services/sos_service.dart';
import '../theme/munji_theme.dart';
import '../widgets/munji_buttons.dart';
import '../widgets/sos_bar.dart';
import 'sos_screen.dart';

/// Shows each alert of [PatientAlertFeed] over whatever the patient is
/// doing, and as a notification too while the app is not on the screen
/// (check_patch, which has no screen, as a quieter one of its own). A
/// second alert that asks while the question is still open gets the same
/// answer; one that comes after it closed asks again. An emergent one ends
/// the question. Nothing covers the SOS screen; an alert waits until it
/// closes.
class PatientAlertHost extends StatefulWidget {
  const PatientAlertHost({
    super.key,
    required this.patientId,
    required this.isArabic,
    required this.child,
    this.call = callAmbulance,
    this.watch,
    this.now = DateTime.now,
  });

  final String patientId;
  final bool isArabic;
  final Widget child;
  final Future<bool> Function() call;
  final SosWatch? watch;
  final DateTime Function() now;

  @override
  State<PatientAlertHost> createState() => _PatientAlertHostState();
}

class _PatientAlertHostState extends State<PatientAlertHost>
    with WidgetsBindingObserver {
  late final StreamSubscription<PatientAlert> _sub;
  final _notifier = AlertNotifier.instance;
  final _device = DeviceNotifier.instance;
  final _seen = <String>{};
  final _deviceSeen = <String>{};
  final _waiting = <PatientAlert>[];
  PatientAlertSession? _top;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _sub = PatientAlertFeed.instance.alerts(widget.patientId).listen(
      (a) {
        if (_take(a) && !_onScreen) {
          _quietly(() => _notifier.show(a, isArabic: widget.isArabic));
        } else if (a.kind == 'check_patch' &&
            !_onScreen &&
            _deviceSeen.add(a.eventId)) {
          // The patch: an ordinary notification, once, and no screen.
          _quietly(() => _device.show(a, isArabic: widget.isArabic));
        }
      },
      onError: (Object e) => debugPrint('[alert] feed: $e'),
    );
    SosBar.screenOpen.addListener(_next);
    // Pressed while the app runs: the alert is already up. After the app
    // was closed, this is what brings it back.
    _notifier.onPressed = (a) {
      if (a.patientId == widget.patientId) _take(a);
    };
    _quietly(_notifier.askPermission);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _notifier.onPressed = null;
    SosBar.screenOpen.removeListener(_next);
    _sub.cancel();
    super.dispose();
  }

  /// Unknown counts as not on the screen: a notification too many is better
  /// than an alert nobody sees.
  static bool get _onScreen =>
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;

  // The alert's screen is up by now, or waits behind the SOS.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _quietly(_notifier.clear);
  }

  /// A phone that cannot notify still shows the screens.
  Future<void> _quietly(Future<void> Function() job) async {
    try {
      await job();
    } catch (e) {
      debugPrint('[alert] notification: $e');
    }
  }

  /// False for a device notice, which has no screen of its own here, and for
  /// an alert already dealt with.
  bool _take(PatientAlert a) {
    if (a.tier == AlertTier.tech || !_seen.add(a.eventId)) return false;
    _waiting.add(a);
    _next();
    return true;
  }

  // Not within a build: the navigator cannot change there.
  void _next() {
    if (_waiting.isEmpty || SosBar.screenOpen.value) return;
    scheduleMicrotask(() {
      if (!mounted || SosBar.screenOpen.value) return;
      final all = [..._waiting];
      _waiting.clear();
      all.forEach(_show);
    });
  }

  void _show(PatientAlert a) {
    if (_top?.takes(a) ?? false) return;
    final session = _top = PatientAlertSession(a, now: widget.now);
    Navigator.of(context, rootNavigator: true)
        .push(MaterialPageRoute<void>(
          fullscreenDialog: true,
          builder: (_) => PatientAlertScreen(
            isArabic: widget.isArabic,
            session: session,
            call: widget.call,
            watch: widget.watch,
          ),
        ))
        .whenComplete(session.close);
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

enum PatientAlertStep { asking, answering, ok, alerted }

/// Where one question, or one emergent alert, stands. Apart from the screen,
/// because the screen is not built while the app is in the background, and
/// the 30 seconds and the next alert do not wait for it.
class PatientAlertSession extends ChangeNotifier {
  PatientAlertSession(PatientAlert first, {this.now = DateTime.now})
      : _alerts = [first],
        _shown = first {
    _step = first.asksPatient && left > 0
        ? PatientAlertStep.asking
        : PatientAlertStep.alerted;
    if (_step == PatientAlertStep.asking) {
      _tick = Timer.periodic(const Duration(seconds: 1), (_) => _second());
    }
  }

  final DateTime Function() now;

  /// Every alert this question is for, the first one first.
  final List<PatientAlert> _alerts;

  late PatientAlertStep _step;
  PatientAlertStep get step => _step;

  /// The one the "caregivers were alerted" screen is about.
  PatientAlert _shown;
  PatientAlert get shown => _shown;

  Timer? _tick;
  bool _closed = false;

  /// Whole seconds left to answer. The phone starts counting when it finds
  /// the alert, a moment before the server does. By the clock: a phone may
  /// stop the timers of an app in the background.
  int get left {
    final end = _alerts.first.detectedAt.add(patientAnswerTime);
    final ms = end.difference(now()).inMilliseconds;
    return (ms / 1000).ceil().clamp(0, patientAnswerTime.inSeconds);
  }

  void _second() {
    if (left == 0) {
      _to(PatientAlertStep.alerted);
    } else {
      notifyListeners();
    }
  }

  void _to(PatientAlertStep step, {PatientAlert? shown}) {
    if (_closed) return;
    _step = step;
    _shown = shown ?? _shown;
    if (step != PatientAlertStep.asking) _tick?.cancel();
    notifyListeners();
  }

  /// The screen is gone. Not `dispose`: the page may still slide away.
  void close() {
    _closed = true;
    _tick?.cancel();
  }

  /// True when the question is still open and so deals with [a] too.
  bool takes(PatientAlert a) {
    if (_closed || _step != PatientAlertStep.asking || left == 0) return false;
    if (a.asksPatient) {
      _alerts.add(a);
    } else {
      _to(PatientAlertStep.alerted, shown: a);
    }
    return true;
  }

  Future<void> answer(PatientAnswer answer) async {
    if (_step != PatientAlertStep.asking) return;
    // Symptoms: the caregivers are told whatever becomes of the answer, by
    // the server's own 30 seconds, so the patient does not wait for it.
    _to(answer == PatientAnswer.ok
        ? PatientAlertStep.answering
        : PatientAlertStep.alerted);
    final replies = await Future.wait(
        [for (final a in _alerts) _send(a.eventId, answer)]);
    if (_step != PatientAlertStep.answering) return;
    final late = replies.indexWhere((r) => !(r?.isPatientOk ?? false));
    if (late < 0) {
      _to(PatientAlertStep.ok);
    } else {
      _to(PatientAlertStep.alerted, shown: _alerts[late]);
    }
  }

  /// Tries until the time to answer is over. Null when it never went through.
  Future<AlertReply?> _send(String eventId, PatientAnswer answer) async {
    while (true) {
      try {
        return await AlertActions.instance.patientAnswer(eventId, answer);
      } catch (e) {
        debugPrint('[alert] answer: $e');
      }
      if (left <= 2) return null;
      await Future<void>.delayed(const Duration(seconds: 2));
    }
  }
}

/// An alert of the AI on the patient's phone: the symptom question with its
/// 30 seconds, then either "all right" or the same screen as after an SOS.
/// An emergent alert goes straight to that one. The call screen never opens
/// by itself here.
class PatientAlertScreen extends StatefulWidget {
  const PatientAlertScreen({
    super.key,
    required this.isArabic,
    required this.session,
    this.call = callAmbulance,
    this.watch,
  });

  final bool isArabic;
  final PatientAlertSession session;
  final Future<bool> Function() call;
  final SosWatch? watch;

  @override
  State<PatientAlertScreen> createState() => _PatientAlertScreenState();
}

class _PatientAlertScreenState extends State<PatientAlertScreen> {
  Timer? _buzz;
  int _ticks = 0;

  PatientAlertSession get _session => widget.session;
  PatientAlert get _shown => _session.shown;
  AlertStrings get t => AlertStrings(widget.isArabic);

  @override
  void initState() {
    super.initState();
    _session.addListener(_changed);
    HapticFeedback.vibrate();
    // Three times, then now and again while the question is open.
    _buzz = Timer.periodic(const Duration(seconds: 1), (timer) {
      _ticks++;
      final asking = _session.step == PatientAlertStep.asking;
      if (_ticks < 3 || (asking && _ticks % 5 == 0)) HapticFeedback.vibrate();
      if (!asking && _ticks >= 3) timer.cancel();
    });
  }

  @override
  void dispose() {
    _buzz?.cancel();
    _session.removeListener(_changed);
    super.dispose();
  }

  void _changed() => setState(() {});

  @override
  Widget build(BuildContext context) => switch (_session.step) {
        PatientAlertStep.asking => PopScope(canPop: false, child: _question()),
        PatientAlertStep.answering => PopScope(canPop: false, child: _answering()),
        PatientAlertStep.ok => _ok(),
        PatientAlertStep.alerted => SosScreen(
            key: ValueKey(_shown.eventId),
            isArabic: widget.isArabic,
            alert: SosAlert(
                eventId: _shown.eventId,
                patientId: _shown.patientId,
                detectedAt: _shown.detectedAt),
            state: PatientAlertFeed.instance.stateOf(_shown.eventId),
            call: widget.call,
            watch: widget.watch,
          ),
      };

  // The buttons stay in reach whatever the text size; the rest scrolls.
  Widget _question() {
    final symptoms = t.symptoms;
    return Scaffold(
      backgroundColor: MunjiColors.alertBg,
      body: SafeArea(
        // Small and close, so that every symptom shows without scrolling on
        // a phone of 360 x 740.
        child: ListView(
          padding: const EdgeInsets.symmetric(
              horizontal: MunjiSpace.lg, vertical: MunjiSpace.sm),
          children: [
            _Countdown(seconds: _session.left, unit: t.second),
            Text(t.secondsLeft(_session.left),
                textAlign: TextAlign.center, style: MunjiText.alertSmall),
            const SizedBox(height: MunjiSpace.sm),
            Text(t.attention,
                textAlign: TextAlign.center, style: MunjiText.alertTitle),
            Text(t.sitDown,
                textAlign: TextAlign.center,
                style: MunjiText.alertBody
                    .copyWith(color: MunjiColors.alertText2)),
            const SizedBox(height: MunjiSpace.sm),
            Text(t.feelAny, style: MunjiText.alertTitle),
            for (final (i, (icon, text)) in symptoms.indexed)
              AlertLine(
                  icon: Icon(icon, size: 24, color: MunjiColors.attentionIcon),
                  text: text,
                  dense: true,
                  last: i == symptoms.length - 1),
          ],
        ),
      ),
      bottomNavigationBar: MunjiActionZone(
        children: [
          MunjiBigButton(
              text: t.haveSymptoms,
              icon: Icons.priority_high_rounded,
              onPressed: () => _session.answer(PatientAnswer.symptoms)),
          MunjiBigButton(
              text: t.imFine,
              icon: Icons.check_rounded,
              kind: MunjiButtonKind.tonal,
              onPressed: () => _session.answer(PatientAnswer.ok)),
        ],
      ),
    );
  }

  Widget _answering() => Scaffold(
        backgroundColor: MunjiColors.alertBg,
        body: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const CircularProgressIndicator(color: MunjiColors.calm),
              const SizedBox(height: MunjiSpace.xl),
              Text(t.sendingAnswer, style: MunjiText.alertTitle),
            ],
          ),
        ),
      );

  Widget _ok() => Scaffold(
        backgroundColor: MunjiColors.alertBg,
        body: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(MunjiSpace.xxl),
              child: Column(
                children: [
                  const Icon(Icons.check_circle_outline_rounded,
                      size: 72, color: MunjiColors.calm),
                  const SizedBox(height: MunjiSpace.lg),
                  Semantics(
                    liveRegion: true,
                    child: Text('${t.okTitle}. ${t.okBody}',
                        textAlign: TextAlign.center,
                        style: MunjiText.alertTitle),
                  ),
                  const SizedBox(height: MunjiSpace.xxl),
                  MunjiBackPill(
                      text: t.done,
                      onPressed: () => Navigator.of(context).pop()),
                ],
              ),
            ),
          ),
        ),
      );
}

/// The seconds left, in a circle with a halo that slowly grows and shrinks.
class _Countdown extends StatefulWidget {
  const _Countdown({required this.seconds, required this.unit});
  final int seconds;
  final String unit;

  @override
  State<_Countdown> createState() => _CountdownState();
}

class _CountdownState extends State<_Countdown>
    with SingleTickerProviderStateMixin {
  static const _size = 72.0, _halo = 9.0;

  // Two seconds each way.
  late final _breath =
      AnimationController(vsync: this, duration: const Duration(seconds: 2));
  late final _grow = CurvedAnimation(parent: _breath, curve: Curves.easeInOut);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.disableAnimationsOf(context)) {
      _breath.value = 0;
    } else if (!_breath.isAnimating) {
      _breath.repeat(reverse: true);
    }
  }

  @override
  void dispose() {
    _grow.dispose();
    _breath.dispose();
    super.dispose();
  }

  // The sentence under it says the same to a screen reader.
  @override
  Widget build(BuildContext context) => ExcludeSemantics(
        child: SizedBox(
          height: _size + 2 * _halo,
          child: Stack(
            alignment: Alignment.center,
            children: [
              ScaleTransition(
                scale: Tween(begin: 1.0, end: (_size + 2 * _halo) / _size)
                    .animate(_grow),
                child: Container(
                  width: _size,
                  height: _size,
                  decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: MunjiColors.attentionIcon.withValues(alpha: 0.2)),
                ),
              ),
              Container(
                width: _size,
                height: _size,
                padding: const EdgeInsets.all(MunjiSpace.sm),
                decoration: const BoxDecoration(
                    shape: BoxShape.circle, color: MunjiColors.attentionBg),
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Column(
                    children: [
                      Text('${widget.seconds}', style: MunjiText.alertCount),
                      Text(widget.unit,
                          style: MunjiText.alertSmall
                              .copyWith(color: MunjiColors.attention)),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      );
}
