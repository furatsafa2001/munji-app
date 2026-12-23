import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../l10n/sos_strings.dart';
import '../services/sos_call.dart';
import '../services/sos_service.dart';
import '../theme/munji_theme.dart';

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
                ElevatedButton(
                  onPressed: () {
                    _tick?.cancel();
                    Navigator.of(context).pop();
                  },
                  style: ElevatedButton.styleFrom(
                    backgroundColor: Colors.white,
                    foregroundColor: MunjiColors.danger700,
                    minimumSize: const Size.fromHeight(80),
                  ),
                  child: Text(t.cancel,
                      style:
                          MunjiText.h1.copyWith(color: MunjiColors.danger700)),
                ),
              ],
            ),
          ),
        ),
      );

  Widget _after() {
    final alert = _alert;
    return Scaffold(
      backgroundColor: MunjiColors.bg,
      appBar: AppBar(
        backgroundColor: MunjiColors.bg,
        automaticallyImplyLeading: false,
        title: Text(t.afterTitle, style: MunjiText.h2),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(t.close, style: MunjiText.body),
          ),
        ],
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(MunjiSpace.lg),
          children: [
            if (alert == null)
              _StatusCard(text: t.sending, busy: true)
            else
              _AlertStatus(
                  key: ValueKey(alert.eventId),
                  alert: alert,
                  t: t,
                  state: widget.state,
                  watch: widget.watch),
            const SizedBox(height: MunjiSpace.lg),
            if (_callFailed) ...[
              Text(t.callFailed,
                  style: MunjiText.h3.copyWith(color: MunjiColors.danger700)),
              const SizedBox(height: MunjiSpace.md),
            ],
            AmbulanceButton(isArabic: widget.isArabic, onPressed: _call),
            const SizedBox(height: MunjiSpace.xxl),
            Text(t.guidanceTitle, style: MunjiText.h3),
            const SizedBox(height: MunjiSpace.sm),
            for (final line in t.guidance)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: MunjiSpace.sm),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Icon(Icons.check_circle_outline_rounded,
                        size: 22, color: MunjiColors.blue),
                    const SizedBox(width: MunjiSpace.md),
                    Expanded(child: Text(line, style: MunjiText.h3)),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// The button that opens the call screen on the ambulance number.
class AmbulanceButton extends StatelessWidget {
  const AmbulanceButton(
      {super.key, required this.isArabic, required this.onPressed});
  final bool isArabic;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => ElevatedButton.icon(
        onPressed: onPressed,
        style: ElevatedButton.styleFrom(
          backgroundColor: MunjiColors.red,
          foregroundColor: Colors.white,
          minimumSize: const Size.fromHeight(64),
        ),
        icon: const Icon(Icons.call_rounded, size: 26),
        label: Text(SosStrings(isArabic).call,
            textAlign: TextAlign.center,
            style: MunjiText.h3.copyWith(color: Colors.white)),
      );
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
            return _StatusCard(
                text: t.acked(ack.name),
                icon: Icons.how_to_reg_rounded,
                color: MunjiColors.ok700);
          }
          if (state == SosSendState.expired) {
            return _StatusCard(
                text: t.expired(widget.alert.detectedAt),
                icon: Icons.error_outline_rounded,
                color: MunjiColors.danger700);
          }
          if (_hasCaregiver == false) {
            return _StatusCard(
                text: t.noCaregiver,
                icon: Icons.person_off_outlined,
                color: MunjiColors.warn700);
          }
          return switch (state) {
            SosSendState.sending => _StatusCard(text: t.sending, busy: true),
            SosSendState.sent => _StatusCard(
                text: t.sent,
                icon: Icons.check_circle_rounded,
                color: MunjiColors.ok700),
            SosSendState.failed => _StatusCard(
                text: t.failed,
                icon: Icons.sync_problem_rounded,
                color: MunjiColors.warn700),
            SosSendState.expired => const SizedBox.shrink(), // above
          };
        },
      );
}

class _StatusCard extends StatelessWidget {
  const _StatusCard({
    required this.text,
    this.icon,
    this.color = MunjiColors.blue,
    this.busy = false,
  });
  final String text;
  final IconData? icon;
  final Color color;
  final bool busy;

  @override
  Widget build(BuildContext context) => Semantics(
        liveRegion: true,
        child: Container(
          padding: const EdgeInsets.all(MunjiSpace.xl),
          decoration: BoxDecoration(
            color: MunjiColors.surface,
            borderRadius: BorderRadius.circular(MunjiRadius.r3),
            border: Border.all(color: MunjiColors.line),
          ),
          child: Row(
            children: [
              if (busy)
                const SizedBox(
                    width: 28,
                    height: 28,
                    child: CircularProgressIndicator(strokeWidth: 3))
              else
                Icon(icon, size: 30, color: color),
              const SizedBox(width: MunjiSpace.lg),
              Expanded(
                  child:
                      Text(text, style: MunjiText.h3.copyWith(color: color))),
            ],
          ),
        ),
      );
}
