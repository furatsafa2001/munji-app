import 'dart:async';

import 'package:flutter/material.dart';

import '../l10n/alert_strings.dart';
import '../services/alert_service.dart';
import '../services/history_data.dart';
import '../theme/munji_theme.dart';
import '../widgets/munji_widgets.dart';
import '../widgets/open_screen.dart';
import '../widgets/vitals.dart' show DetailHeader;
import 'caregiver_alerts_screen.dart';

/// "My past alerts": the patient's own alerts (users/{uid}/events), the
/// newest 20, newest first, as the caregiver's tab reads them. Emergent and
/// urgent only: device notices stay off the patient's side. Each row says
/// what happened; a tap opens the alert's detail ([AlertScreen] for the
/// patient). A live alert is answered on the AI alert screen, not here.
class PatientAlertsScreen extends StatefulWidget {
  const PatientAlertsScreen({
    super.key,
    required this.isArabic,
    required this.uid,
    required this.events,
    this.fullName = '',
    this.history,
  });

  final bool isArabic;

  /// The signed-in patient.
  final String uid;
  final AlertEvents events;

  /// The patient's name, for an alert's ECG and its PDF.
  final String fullName;

  /// Reads an alert's ECG; HistoryRepository() when null.
  final HistoryRepository? history;

  @override
  State<PatientAlertsScreen> createState() => _PatientAlertsScreenState();
}

class _PatientAlertsScreenState extends State<PatientAlertsScreen> {
  StreamSubscription<List<AlertEvent>>? _sub;
  Timer? _retry;
  List<AlertEvent>? _events;
  bool _failed = false;

  static const _retryAfter = Duration(seconds: 5);

  AlertStrings get t => AlertStrings(widget.isArabic);

  @override
  void initState() {
    super.initState();
    _listen();
  }

  @override
  void dispose() {
    _retry?.cancel();
    _sub?.cancel();
    super.dispose();
  }

  void _listen() {
    _retry?.cancel();
    _sub?.cancel();
    _sub = widget.events.latest(widget.uid).listen(
      (list) => setState(() {
        _events = list;
        _failed = false;
      }),
      // A stream that failed stays failed. The alerts already read stay.
      onError: (Object e) {
        debugPrint('[alert] my events: ${e.runtimeType}');
        setState(() => _failed = true);
        _retry = Timer(_retryAfter, _listen);
      },
    );
  }

  void _open(AlertEvent e) => openScreen<void>(
        context,
        (_) => AlertScreen(
          isArabic: widget.isArabic,
          uid: widget.uid,
          patientId: widget.uid,
          eventId: e.eventId,
          firstName: '',
          fullName: widget.fullName,
          events: widget.events,
          history: widget.history,
          forPatient: true,
        ),
      );

  @override
  Widget build(BuildContext context) {
    final events = _events;
    final list = [
      for (final e in events ?? const <AlertEvent>[])
        if (!e.isTech) e
    ]..sort((a, b) => b.createdAt.compareTo(a.createdAt));

    return Scaffold(
      backgroundColor: MunjiColors.bg,
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(
              MunjiSpace.lg, MunjiSpace.md, MunjiSpace.lg, MunjiSpace.xxl),
          children: [
            DetailHeader(title: t.myPastAlerts),
            const SizedBox(height: MunjiSpace.lg),
            if (_failed) ...[
              MunjiError(t.loadFailed),
              const SizedBox(height: MunjiSpace.md),
            ],
            for (final e in list)
              Padding(
                key: ValueKey(e.eventId),
                padding: const EdgeInsets.only(bottom: MunjiSpace.sm),
                child: _Row(event: e, t: t, onTap: () => _open(e)),
              ),
            if (events == null && !_failed)
              const Padding(
                padding: EdgeInsets.only(top: 40),
                child: Center(child: CircularProgressIndicator()),
              )
            else if (events != null && list.isEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 40),
                child: Text(t.noPastAlerts,
                    textAlign: TextAlign.center,
                    style: MunjiText.body.copyWith(color: MunjiColors.slate)),
              ),
          ],
        ),
      ),
    );
  }
}

/// One past alert: its name, when, and what happened.
class _Row extends StatelessWidget {
  const _Row({required this.event, required this.t, required this.onTap});

  final AlertEvent event;
  final AlertStrings t;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final e = event;
    final color = alertColor(e.tier);
    final happened = ambulanceLine(e, t) ?? patientStatus(e, t);
    return MunjiCard(
      onTap: onTap,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(alertIcon(e.tier), color: color, size: 24),
          const SizedBox(width: MunjiSpace.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(t.forPatient(e.kind, e.tier),
                    style: MunjiText.h3.copyWith(color: MunjiColors.ink)),
                const SizedBox(height: MunjiSpace.xs),
                Text(happened,
                    style: MunjiText.label.copyWith(color: MunjiColors.ink)),
                Text(t.when(e.at),
                    style: MunjiText.label.copyWith(color: MunjiColors.slate)),
              ],
            ),
          ),
          const Icon(Icons.chevron_right, size: 20, color: MunjiColors.muted),
        ],
      ),
    );
  }
}
