import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../l10n/sos_strings.dart';
import '../services/sos_call.dart';
import '../services/sos_service.dart';
import '../theme/munji_theme.dart';
import '../widgets/munji_buttons.dart';

/// The countdown from 5, then the state of the alert.
///
/// At 0, in this order: the alert is saved, its sending starts, and the call
/// screen opens on the ambulance number without waiting for the server.
/// Leaving before that, by Cancel or by going back, does nothing at all.
class SosScreen extends StatefulWidget {
  const SosScreen({
    super.key,
    required this.isArabic,
    this.alert,
    this.state,
    this.call = callAmbulance,
    this.watch,
  });

  final bool isArabic;

  /// An alert already raised: shows its state, with no countdown.
  final SosAlert? alert;

  /// How sending [alert] is going, when it is not an SOS (an alert of the
  /// AI). By default [SosAlerts] says.
  final ValueListenable<SosSendState>? state;

  final Future<bool> Function() call;
  final SosWatch? watch;

  static const seconds = 5;

  @override
  State<SosScreen> createState() => _SosScreenState();
}

class _SosScreenState extends State<SosScreen> with WidgetsBindingObserver {
  int _left = SosScreen.seconds;
  Timer? _tick;
  late bool _raised = widget.alert != null;
  late SosAlert? _alert = widget.alert;
  bool _callFailed = false;
  bool _callOnReturn = false;

  SosStrings get t => SosStrings(widget.isArabic);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (_raised) return;
    HapticFeedback.lightImpact();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      HapticFeedback.lightImpact();
      setState(() => _left--);
      if (_left == 0) {
        _tick?.cancel();
        _finish();
      }
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && _callOnReturn) {
      _callOnReturn = false;
      _call();
    }
  }

  Future<void> _finish() async {
    setState(() => _raised = true);
    try {
      final alert = await SosAlerts.instance.raise();
      if (mounted) setState(() => _alert = alert);
    } catch (e) {
      debugPrint('[sos] raise: $e'); // the call matters more
    }
    // A phone does not let an app in the background open the call screen.
    final s = WidgetsBinding.instance.lifecycleState;
    if (mounted &&
        (s == AppLifecycleState.paused || s == AppLifecycleState.hidden)) {
      _callOnReturn = true;
      return;
    }
    await _call();
  }

  Future<void> _call() async {
    final ok = await widget.call();
    if (mounted) setState(() => _callFailed = !ok);
  }

  @override
  Widget build(BuildContext context) => PopScope(
        // The page takes a moment to slide away; the count stops now.
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) return;
          _tick?.cancel();
          final alert = _alert;
          if (alert != null) SosAlerts.instance.dismiss(alert.eventId);
        },
        child: _raised ? _after() : _countdown(),
      );

  Widget _countdown() => Scaffold(
        backgroundColor: MunjiColors.red,
        body: SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(MunjiSpace.xxl),
            child: Column(
              children: [
                Text(t.countdownTitle,
                    textAlign: TextAlign.center,
                    style: MunjiText.h2.copyWith(color: Colors.white)),
                Expanded(
                  child: Center(
                    child: FittedBox(
                      child: Semantics(
                        liveRegion: true,
                        child: Text('$_left',
                            style: MunjiText.h1.copyWith(
                                fontSize: 200,
                                height: 1.1,
                                color: Colors.white)),
                      ),
                    ),
                  ),
                ),
                Text(t.countdownSub,
                    textAlign: TextAlign.center,
                    style: MunjiText.body.copyWith(color: Colors.white)),
                const SizedBox(height: MunjiSpace.lg),
                MunjiBigButton(
                  text: t.cancel,
                  icon: Icons.close_rounded,
                  kind: MunjiButtonKind.onRed,
                  onPressed: () {
                    _tick?.cancel();
                    Navigator.of(context).pop();
                  },
                ),
              ],
            ),
          ),
        ),
      );

  Widget _after() {
    final alert = _alert;
    final guidance = t.guidance;
    return Scaffold(
      backgroundColor: MunjiColors.alertBg,
      appBar: AppBar(
        backgroundColor: MunjiColors.alertBg,
        surfaceTintColor: Colors.transparent,
        automaticallyImplyLeading: false,
        toolbarHeight: 64,
        titleSpacing: MunjiSpace.lg,
        title: Row(
          children: [
            MunjiBackPill(
                text: t.close, onPressed: () => Navigator.of(context).pop()),
            const SizedBox(width: MunjiSpace.lg),
            Expanded(child: Text(t.afterTitle, style: MunjiText.alertTitle)),
          ],
        ),
      ),
      body: ListView(
        padding: const EdgeInsets.all(MunjiSpace.lg),
        children: [
          if (alert == null)
            _Status(text: t.sending, busy: true)
          else
            _AlertStatus(
                key: ValueKey(alert.eventId),
                alert: alert,
                t: t,
                state: widget.state,
                watch: widget.watch),
          const SizedBox(height: MunjiSpace.xxl),
          Text(t.guidanceTitle, style: MunjiText.alertSmall),
          for (final (i, (icon, line)) in guidance.indexed)
            AlertLine(
              icon: icon == Icons.directions_car_outlined
                  ? const _NoCar()
                  : Icon(icon, size: 24, color: MunjiColors.calm),
              text: line,
              last: i == guidance.length - 1,
            ),
        ],
      ),
      bottomNavigationBar: MunjiActionZone(
        children: [
          if (_callFailed)
            Text(t.callFailed,
                textAlign: TextAlign.center,
                style:
                    MunjiText.alertBody.copyWith(color: MunjiColors.attention)),
          AmbulanceButton(isArabic: widget.isArabic, onPressed: _call),
        ],
      ),
    );
  }
}

/// A car with a line through it. Material has none.
class _NoCar extends StatelessWidget {
  const _NoCar();

  @override
  Widget build(BuildContext context) => const CustomPaint(
        foregroundPainter: _Slash(),
        child: Icon(Icons.directions_car_outlined,
            size: 24, color: MunjiColors.calm),
      );
}

class _Slash extends CustomPainter {
  const _Slash();

  @override
  void paint(Canvas canvas, Size size) {
    final a = Offset(size.width * .1, size.height * .1);
    final b = Offset(size.width * .9, size.height * .9);
    final line = Paint()..strokeCap = StrokeCap.round;
    canvas.drawLine(
        a, b, line..color = MunjiColors.alertBg..strokeWidth = 5);
    canvas.drawLine(a, b, line..color = MunjiColors.calm..strokeWidth = 2);
  }

  @override
  bool shouldRepaint(_Slash old) => false;
}

/// The button that opens the call screen on the ambulance number.
class AmbulanceButton extends StatelessWidget {
  const AmbulanceButton(
      {super.key, required this.isArabic, required this.onPressed});
  final bool isArabic;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => MunjiBigButton(
      text: SosStrings(isArabic).call,
      icon: Icons.call_rounded,
      onPressed: onPressed);
}

/// Where the alert is: being sent, sent, taken by someone, or not through.
class _AlertStatus extends StatefulWidget {
  const _AlertStatus(
      {super.key,
      required this.alert,
      required this.t,
      this.state,
      this.watch});
  final SosAlert alert;
  final SosStrings t;
  final ValueListenable<SosSendState>? state;
  final SosWatch? watch;

  @override
  State<_AlertStatus> createState() => _AlertStatusState();
}

class _AlertStatusState extends State<_AlertStatus> {
  late final _watch = widget.watch ?? SosWatch();
  late final _state =
      widget.state ?? SosAlerts.instance.stateOf(widget.alert.eventId);
  StreamSubscription<Object?>? _ackSub, _linkSub;
  Timer? _again;
  SosAck? _ack;
  bool? _hasCaregiver;

  @override
  void initState() {
    super.initState();
    _listen();
  }

  void _listen() {
    _ackSub?.cancel();
    _linkSub?.cancel();
    _ackSub = _watch.ack(widget.alert).listen(
        (a) => setState(() => _ack = a ?? _ack), onError: _failed);
    _linkSub = _watch.hasCaregiver(widget.alert.patientId).listen(
        (v) => setState(() => _hasCaregiver = v), onError: _failed);
  }

  // A stream that failed stays failed, and this one brings the ack.
  void _failed(Object e) {
    debugPrint('[sos] listen: $e');
    _again?.cancel();
    _again = Timer(const Duration(seconds: 5), _listen);
  }

  @override
  void dispose() {
    _again?.cancel();
    _ackSub?.cancel();
    _linkSub?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
        valueListenable: _state,
        builder: (context, state, _) {
          final t = widget.t;
          final ack = _ack;
          if (ack != null) {
            return _taken(
                _Status(text: t.acked(ack.name), icon: Icons.how_to_reg_outlined),
                ack);
          }
          if (state == SosSendState.expired) {
            return _Status(
                text: t.expired(widget.alert.detectedAt),
                icon: Icons.error_outline_rounded,
                calm: false);
          }
          if (_hasCaregiver == false) {
            return _Status(
                text: t.noCaregiver,
                icon: Icons.person_off_outlined,
                calm: false);
          }
          return switch (state) {
            SosSendState.sending => _Status(text: t.sending, busy: true),
            SosSendState.sent => _taken(
                _Status(
                    text: t.sent,
                    sub: t.waiting,
                    icon: Icons.notifications_active_outlined),
                null),
            SosSendState.failed => _Status(
                text: t.failed,
                icon: Icons.sync_problem_rounded,
                calm: false),
            SosSendState.expired => const SizedBox.shrink(), // above
          };
        },
      );

  /// [status] with the two steps, only once the alert is really sent. The
  /// phone does not know when that was, so the time is the alert's own.
  Widget _taken(Widget status, SosAck? ack) {
    final t = widget.t;
    final at = ack?.at;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        status,
        const SizedBox(height: MunjiSpace.xl),
        _Step(
            text: t.stepSent, sub: t.when(widget.alert.detectedAt), done: true),
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: Container(
              width: 2,
              height: MunjiSpace.md,
              margin: const EdgeInsetsDirectional.only(start: 24),
              color: MunjiColors.calmBorder),
        ),
        _Step(
            text: t.stepTaken,
            sub: [
              if (ack != null && ack.name.isNotEmpty) ack.name,
              if (at != null) t.when(at),
            ].join(t.ar ? '، ' : ', '),
            done: ack != null),
      ],
    );
  }
}

/// A step of the alert: its dot is full with a check once it happened.
class _Step extends StatelessWidget {
  const _Step({required this.text, required this.sub, required this.done});
  final String text, sub;
  final bool done;

  @override
  Widget build(BuildContext context) => MergeSemantics(
        child: Semantics(
          checked: done,
          child: Row(
            children: [
              SizedBox(
                width: 50, // under the circle of the status
                child: Center(
                  child: Container(
                    width: 24,
                    height: 24,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: done ? MunjiColors.calm : null,
                      border: Border.all(
                          color:
                              done ? MunjiColors.calm : MunjiColors.calmBorder,
                          width: 2),
                    ),
                    child: done
                        ? const Icon(Icons.check_rounded,
                            size: 16, color: Colors.white)
                        : null,
                  ),
                ),
              ),
              const SizedBox(width: MunjiSpace.md),
              Expanded(
                child: Wrap(
                  spacing: MunjiSpace.sm,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(text,
                        style: done
                            ? MunjiText.alertBody
                            : MunjiText.alertBody
                                .copyWith(color: MunjiColors.alertText2)),
                    if (sub.isNotEmpty) Text(sub, style: MunjiText.alertSmall),
                  ],
                ),
              ),
            ],
          ),
        ),
      );
}

class _Status extends StatelessWidget {
  const _Status({
    required this.text,
    this.sub,
    this.icon,
    this.calm = true,
    this.busy = false,
  });
  final String text;
  final String? sub;
  final IconData? icon;

  /// False when the patient should know that something is not right.
  final bool calm;
  final bool busy;

  @override
  Widget build(BuildContext context) => Semantics(
        liveRegion: true,
        child: Row(
          children: [
            Container(
              width: 50,
              height: 50,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: calm ? MunjiColors.calmBg : MunjiColors.attentionBg,
                border: calm ? Border.all(color: MunjiColors.calmBorder) : null,
              ),
              child: busy
                  ? const Padding(
                      padding: EdgeInsets.all(MunjiSpace.md),
                      child: CircularProgressIndicator(
                          strokeWidth: 3, color: MunjiColors.calm))
                  : Icon(icon,
                      size: 26,
                      color:
                          calm ? MunjiColors.calm : MunjiColors.attentionIcon),
            ),
            const SizedBox(width: MunjiSpace.md),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(text,
                      style: calm
                          ? MunjiText.alertTitle
                          : MunjiText.alertTitle
                              .copyWith(color: MunjiColors.attention)),
                  if (sub case final s?) Text(s, style: MunjiText.alertSmall),
                ],
              ),
            ),
          ],
        ),
      );
}
