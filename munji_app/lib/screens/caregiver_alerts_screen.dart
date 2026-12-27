import 'dart:async';

import 'package:flutter/material.dart';

import '../l10n/alert_strings.dart';
import '../l10n/sos_strings.dart';
import '../ai/decision_layer.dart' show recordOn;
import '../services/alert_service.dart';
import '../services/history_data.dart';
import '../services/link_service.dart';
import '../services/sos_call.dart';
import '../theme/munji_theme.dart';
import '../widgets/munji_buttons.dart';
import '../widgets/munji_widgets.dart';
import '../widgets/open_screen.dart';
import '../widgets/vitals.dart' show DetailHeader;
import 'history_screen.dart' show RecordingScreen;
import 'sos_screen.dart' show AmbulanceButton;

Color alertColor(AlertTier tier) => switch (tier) {
      AlertTier.emergent => MunjiColors.danger700,
      AlertTier.urgent => MunjiColors.warn700,
      AlertTier.tech => MunjiColors.slate,
    };

(Color, Color) alertSurface(AlertTier tier) => switch (tier) {
      AlertTier.emergent => (MunjiColors.danger50, MunjiColors.danger200),
      AlertTier.urgent => (MunjiColors.warn50, MunjiColors.warn200),
      AlertTier.tech => (MunjiColors.blue50, MunjiColors.blue100),
    };

IconData alertIcon(AlertTier tier) => switch (tier) {
      AlertTier.emergent => Icons.emergency_rounded,
      AlertTier.urgent => Icons.warning_amber_rounded,
      AlertTier.tech => Icons.sensors_off_rounded,
    };

/// Where an alert stands, in one line.
String _status(AlertEvent e, AlertStrings t, String uid, DateTime now) {
  final ack = e.ack;
  if (e.isPatientOk) return t.patientOk;
  if (ack != null) return t.acked(ack.byName, ack.at, me: ack.by == uid);
  if (e.nobodyAnswered(now)) return t.noReply;
  if (e.isAsking) return t.waitingPatient;
  return t.noAck;
}

/// Where an alert stands, for the patient: their answer, or whether a
/// caregiver took it. The ambulance is its own line ([ambulanceLine]).
String patientStatus(AlertEvent e, AlertStrings t) {
  final ack = e.ack;
  if (e.isPatientOk) return t.youSaidFine;
  if (ack != null) return t.tookYourAlert(ack.byName, ack.at);
  if (e.isAsking) return t.askingYou;
  return t.nobodyTookYours;
}

/// "X called the ambulance", or null when nobody answered that question.
/// The contract has no name in `ambulance`, only the id: a caregiver may
/// not read another's. The one who took the alert is known by name.
String? ambulanceLine(AlertEvent e, AlertStrings t, {String? uid}) {
  final a = e.ambulance;
  if (a == null) return null;
  final name = a.byName.isNotEmpty
      ? a.byName
      : (e.ack?.by == a.by ? e.ack!.byName : '');
  return t.ambulance(name, called: a.called, me: uid != null && a.by == uid);
}

/// The alerts of every linked patient, the open ones first. Also opens the
/// alert a notification asked for ([openAlert]).
///
/// With [patientId], one patient's alerts only, opened from that patient's
/// screen. That one has a back arrow and leaves notifications to the tab.
class CaregiverAlertsScreen extends StatefulWidget {
  const CaregiverAlertsScreen({
    super.key,
    required this.isArabic,
    required this.uid,
    required this.links,
    required this.events,
    this.call = callAmbulance,
    this.now = DateTime.now,
    this.history,
    this.patientId,
  });

  final bool isArabic;

  /// Only this patient's alerts. Null on the Alerts tab: everyone's.
  final String? patientId;

  /// The signed-in caregiver.
  final String uid;

  /// Opens the caregiver's links; again after a failure.
  final Stream<List<CareLink>> Function() links;
  final AlertEvents events;
  final Future<bool> Function() call;
  final DateTime Function() now;

  /// Reads an alert's ECG; HistoryRepository() when null.
  final HistoryRepository? history;

  @override
  State<CaregiverAlertsScreen> createState() => _CaregiverAlertsScreenState();
}

class _CaregiverAlertsScreenState extends State<CaregiverAlertsScreen> {
  StreamSubscription<List<CareLink>>? _linkSub;
  Timer? _tick, _linkRetry;
  List<CareLink>? _links;
  bool _linksFailed = false;

  final _subs = <String, StreamSubscription<List<AlertEvent>>>{};
  final _retries = <String, Timer>{};
  final _events = <String, List<AlertEvent>>{};
  final _failed = <String>{};

  static const _retryAfter = Duration(seconds: 5);

  AlertStrings get t => AlertStrings(widget.isArabic);

  @override
  void initState() {
    super.initState();
    _listenLinks();
    // An alert becomes "nobody answered" by time alone.
    _tick = Timer.periodic(const Duration(seconds: 5), (_) => setState(() {}));
    if (_tab) alertToOpen.addListener(_openAsked);
  }

  /// The Alerts tab, not one patient's list: only the tab opens the alert
  /// a notification asked for.
  bool get _tab => widget.patientId == null;

  @override
  void dispose() {
    if (_tab) {
      alertToOpen.removeListener(_openAsked);
      alertToOpen.value = null; // not for whoever signs in next
    }
    _tick?.cancel();
    _linkRetry?.cancel();
    _linkSub?.cancel();
    for (final s in _subs.values) {
      s.cancel();
    }
    for (final r in _retries.values) {
      r.cancel();
    }
    super.dispose();
  }

  void _listenLinks() {
    _linkSub?.cancel();
    _linkSub = widget.links().listen((links) {
      setState(() {
        _links = links;
        _linksFailed = false;
      });
      _follow({
        for (final l in links)
          if (_tab || l.patientId == widget.patientId) l.patientId
      });
      if (_tab) _openAsked();
    }, onError: (Object e) {
      debugPrint('[alert] links: $e');
      setState(() => _linksFailed = true);
      _linkRetry?.cancel();
      _linkRetry = Timer(_retryAfter, _listenLinks);
    });
  }

  void _follow(Set<String> ids) {
    for (final id in {..._subs.keys, ..._retries.keys}) {
      if (ids.contains(id)) continue;
      _subs.remove(id)?.cancel();
      _retries.remove(id)?.cancel();
      _events.remove(id);
      _failed.remove(id);
    }
    for (final id in ids) {
      if (!_subs.containsKey(id)) _listen(id);
    }
  }

  void _listen(String id) {
    _retries.remove(id)?.cancel();
    _subs[id]?.cancel();
    _subs[id] = widget.events.latest(id).listen(
      (list) => setState(() {
        _events[id] = list;
        _failed.remove(id);
      }),
      // A stream that failed stays failed. The alerts already read stay.
      onError: (Object e) {
        debugPrint('[alert] events: $e');
        setState(() => _failed.add(id));
        _retries[id]?.cancel();
        _retries[id] = Timer(_retryAfter, () => _listen(id));
      },
    );
  }

  String _name(String patientId) {
    for (final l in _links ?? const <CareLink>[]) {
      if (l.patientId == patientId) return firstNameOf(l.patientName);
    }
    return '';
  }

  /// The patient's full name from the link, as CaregiverPatientScreen
  /// shows it: for the alert's ECG and its PDF.
  String _fullName(String patientId) {
    for (final l in _links ?? const <CareLink>[]) {
      if (l.patientId == patientId && l.patientName.isNotEmpty) return l.patientName;
    }
    return widget.isArabic ? 'المريض' : 'Patient';
  }

  void _openAsked() {
    final ref = alertToOpen.value;
    if (ref == null || _links == null) return;
    // Not within a build or another listener's turn.
    scheduleMicrotask(() {
      if (!mounted || alertToOpen.value != ref) return;
      alertToOpen.value = null;
      _open(ref.patientId, ref.eventId);
    });
  }

  Widget _alert(String patientId, String eventId) => AlertScreen(
        isArabic: widget.isArabic,
        uid: widget.uid,
        patientId: patientId,
        eventId: eventId,
        firstName: _name(patientId),
        fullName: _fullName(patientId),
        events: widget.events,
        call: widget.call,
        now: widget.now,
        history: widget.history,
      );

  /// From a notification: always pushed, never taken for a double tap.
  void _open(String patientId, String eventId) =>
      Navigator.of(context, rootNavigator: true).push(MaterialPageRoute<void>(
        builder: (_) => _alert(patientId, eventId),
      ));

  /// From a tap: a quick double tap opens it once.
  void _tapped(String patientId, String eventId) => openScreen<void>(
        context,
        (_) => _alert(patientId, eventId),
        rootNavigator: true,
      );

  @override
  Widget build(BuildContext context) {
    final now = widget.now();
    // On one patient's list, only that patient's link counts.
    final links = _links
        ?.where((l) => _tab || l.patientId == widget.patientId)
        .toList();
    final all = [
      for (final list in _events.values)
        for (final e in list)
          if (!e.isHidden(now)) e
    ]..sort((a, b) => b.createdAt.compareTo(a.createdAt));
    final open = [...all.where((e) => e.isOpen(now))];
    final earlier = [...all.where((e) => !e.isOpen(now))];
    final loading = links == null ||
        links.any((l) =>
            !_events.containsKey(l.patientId) &&
            !_failed.contains(l.patientId));

    return Scaffold(
      backgroundColor: MunjiColors.bg,
      body: SafeArea(
        bottom: false,
        child: ListView(
          padding: const EdgeInsets.fromLTRB(
              MunjiSpace.lg, MunjiSpace.md, MunjiSpace.lg, MunjiSpace.xxl),
          children: [
            if (_tab)
              Text(t.title, style: MunjiText.h1)
            else
              DetailHeader(title: t.alertsOf(_name(widget.patientId!))),
            const SizedBox(height: MunjiSpace.lg),
            if (_linksFailed) ...[
              MunjiError(t.loadFailed),
              const SizedBox(height: MunjiSpace.md),
            ],
            for (final id in _failed) ...[
              MunjiError(t.loadFailedFor(_name(id))),
              const SizedBox(height: MunjiSpace.md),
            ],
            if (open.isNotEmpty) ...[
              MunjiSectionLabel(t.open),
              for (final e in open) _tile(e, now),
              const SizedBox(height: MunjiSpace.md),
            ],
            if (earlier.isNotEmpty) ...[
              MunjiSectionLabel(t.earlier),
              for (final e in earlier) _tile(e, now),
            ],
            if (loading && !_linksFailed)
              const Padding(
                padding: EdgeInsets.only(top: 40),
                child: Center(child: CircularProgressIndicator()),
              )
            else if (all.isEmpty && _failed.isEmpty && links != null)
              Padding(
                padding: const EdgeInsets.only(top: 40),
                child: Text(links.isEmpty ? t.noPatient : t.none,
                    textAlign: TextAlign.center,
                    style: MunjiText.body.copyWith(color: MunjiColors.slate)),
              ),
          ],
        ),
      ),
    );
  }

  Widget _tile(AlertEvent e, DateTime now) => Padding(
        key: ValueKey(e.eventId),
        padding: const EdgeInsets.only(bottom: MunjiSpace.sm),
        child: _AlertTile(
          event: e,
          t: t,
          firstName: _name(e.patientId),
          status: e.isTech ? null : _status(e, t, widget.uid, now),
          open: e.isOpen(now),
          onTap: e.isTech ? null : () => _tapped(e.patientId, e.eventId),
        ),
      );
}

class _AlertTile extends StatelessWidget {
  const _AlertTile({
    required this.event,
    required this.t,
    required this.firstName,
    required this.status,
    required this.open,
    required this.onTap,
  });

  final AlertEvent event;
  final AlertStrings t;
  final String firstName;

  /// None on a device notice: that is one line.
  final String? status;
  final bool open;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final e = event;
    final color = alertColor(e.tier);
    final (bg, border) = alertSurface(e.tier);
    final kind = t.forCaregiver(e.kind, e.tier, firstName);
    final status = this.status;
    return MunjiCard(
      onTap: onTap,
      color: open ? bg : null,
      borderColor: open ? border : null,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(alertIcon(e.tier), color: color, size: 24),
          const SizedBox(width: MunjiSpace.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                    status == null ? kind : '${t.patientOr(firstName)}: $kind',
                    style: (status == null ? MunjiText.body : MunjiText.h3)
                        .copyWith(color: open ? color : MunjiColors.ink)),
                const SizedBox(height: MunjiSpace.xs),
                if (status != null)
                  Text(status,
                      style:
                          MunjiText.label.copyWith(color: MunjiColors.ink)),
                Text(t.when(e.at),
                    style:
                        MunjiText.label.copyWith(color: MunjiColors.slate)),
              ],
            ),
          ),
          if (onTap != null)
            const Icon(Icons.chevron_right, size: 20, color: MunjiColors.muted),
        ],
      ),
    );
  }
}

/// One alert: who, what and when, whether someone took it, and what the
/// caregiver can do.
///
/// [forPatient]: the patient's own past alert, from "My past alerts". The
/// same facts and the ECG, and nothing to do: no ambulance button, no
/// "on my way", no ambulance question. A live alert is answered on the AI
/// alert screen, not here.
class AlertScreen extends StatefulWidget {
  const AlertScreen({
    super.key,
    required this.isArabic,
    required this.uid,
    required this.patientId,
    required this.eventId,
    required this.firstName,
    required this.events,
    this.fullName = '',
    this.call = callAmbulance,
    this.now = DateTime.now,
    this.history,
    this.forPatient = false,
  });

  final bool isArabic;
  final bool forPatient;
  final String uid;
  final String patientId;
  final String eventId;
  final String firstName;
  final AlertEvents events;

  /// The patient's full name from the link, for the alert's ECG.
  final String fullName;
  final Future<bool> Function() call;
  final DateTime Function() now;

  /// Reads the alert's ECG; HistoryRepository() when null.
  final HistoryRepository? history;

  @override
  State<AlertScreen> createState() => _AlertScreenState();
}

class _AlertScreenState extends State<AlertScreen> {
  StreamSubscription<AlertEvent?>? _sub;
  Timer? _tick;
  AlertEvent? _event;
  bool _loaded = false, _loadFailed = false;

  /// What the functions answered; the document follows a moment later.
  AlertReply? _ackReply, _ambulanceReply;
  bool _busy = false, _actionFailed = false, _callFailed = false;

  late final HistoryRepository _history = widget.history ?? HistoryRepository();
  bool _openingStrip = false, _stripFailed = false;

  AlertStrings get t => AlertStrings(widget.isArabic);

  @override
  void initState() {
    super.initState();
    _listen();
    // The ambulance question comes by time alone.
    _tick = Timer.periodic(const Duration(seconds: 1), (_) => setState(() {}));
  }

  @override
  void dispose() {
    _tick?.cancel();
    _sub?.cancel();
    super.dispose();
  }

  void _listen() {
    _sub?.cancel();
    _sub = widget.events.one(widget.patientId, widget.eventId).listen(
        (e) => setState(() {
              _event = e;
              _loaded = true;
              _loadFailed = false;
            }), onError: (Object e) {
      debugPrint('[alert] event: $e');
      setState(() => _loadFailed = true);
    });
  }

  Future<void> _do(Future<void> Function() action) async {
    if (_busy) return; // two quick taps are one
    setState(() {
      _busy = true;
      _actionFailed = false;
    });
    try {
      await action();
    } catch (e) {
      debugPrint('[alert] action: $e');
      _actionFailed = true;
    }
    if (mounted) setState(() => _busy = false);
  }

  void _ack() => _do(() async => _ackReply = await AlertActions.instance
      .ack(widget.patientId, widget.eventId));

  void _ambulance(bool called) =>
      _do(() async => _ambulanceReply = await AlertActions.instance
          .ambulance(widget.patientId, widget.eventId, called: called));

  /// Opens the alert's ECG, read-only: the caregiver can look and share,
  /// never keep or delete.
  Future<void> _openStrip(String stripId) async {
    if (_openingStrip) return; // two quick taps open it once
    setState(() {
      _openingStrip = true;
      _stripFailed = false;
    });
    Recording? r;
    try {
      r = await _history.one(stripId, uid: widget.patientId);
    } catch (e) {
      debugPrint('[alert] strip: ${e.runtimeType}');
    }
    if (!mounted) return;
    setState(() {
      _openingStrip = false;
      _stripFailed = r == null;
    });
    final rec = r;
    if (rec == null) return;
    await openScreen<void>(
      context,
      (_) => RecordingScreen(
        recording: rec,
        isArabic: widget.isArabic,
        fullName: widget.fullName,
        repository: _history,
        readOnly: true,
      ),
    );
  }

  /// The alert's ECG: a button once it is there; a line while it is on
  /// its way, for a kind that keeps one; nothing for a kind that keeps none.
  List<Widget> _strip(AlertEvent e) {
    final id = e.stripId;
    const gap = SizedBox(height: MunjiSpace.lg);
    if (id != null) {
      return [
        gap,
        OutlinedButton.icon(
          onPressed: _openingStrip ? null : () => _openStrip(id),
          style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(52)),
          icon: _openingStrip
              ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
              : const Icon(Icons.monitor_heart_outlined),
          label: Text(t.stripButton, style: MunjiText.h3.copyWith(color: MunjiColors.blue)),
        ),
        if (_stripFailed) ...[const SizedBox(height: MunjiSpace.sm), MunjiError(t.stripFailed)],
      ];
    }
    if (recordOn.contains(e.kind)) {
      return [gap, Text(t.stripComing, style: MunjiText.body)];
    }
    return const [];
  }

  Future<void> _call() async {
    final ok = await widget.call();
    if (mounted) setState(() => _callFailed = !ok);
  }

  @override
  Widget build(BuildContext context) {
    final e = _event?.withReply(_ackReply).withReply(_ambulanceReply);
    return Scaffold(
      backgroundColor: MunjiColors.alertBg,
      bottomNavigationBar:
          widget.forPatient || e == null || e.isTech || e.isPatientOk
              ? null
              : _actions(e),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(MunjiSpace.lg),
          children: [
            DetailHeader(
                title: widget.forPatient
                    ? t.pastAlert
                    : t.patientOr(widget.firstName)),
            const SizedBox(height: MunjiSpace.lg),
            if (_loadFailed) ...[
              MunjiError(t.loadFailed),
              TextButton(onPressed: _listen, child: Text(t.retry)),
            ],
            if (e != null && widget.forPatient)
              ..._patientBody(e)
            else if (e != null)
              ..._body(e, widget.now())
            else if (_loaded)
              Text(t.gone, textAlign: TextAlign.center, style: MunjiText.body)
            else if (!_loadFailed)
              const Center(child: CircularProgressIndicator()),
          ],
        ),
      ),
    );
  }

  /// The patient's own past alert: what, when, the ECG, what happened.
  /// No advice: it was for the moment, and the alert is over.
  List<Widget> _patientBody(AlertEvent e) {
    const gap = SizedBox(height: MunjiSpace.lg);
    final ambulance = ambulanceLine(e, t);
    return [
      _head(e, t.forPatient(e.kind, e.tier), null),
      ..._strip(e),
      gap,
      Text(patientStatus(e, t), style: MunjiText.h3),
      if (ambulance != null) ...[gap, Text(ambulance, style: MunjiText.h3)],
    ];
  }

  Widget _head(AlertEvent e, String kind, String? advice) {
    final color = alertColor(e.tier);
    final (bg, border) = alertSurface(e.tier);
    return MunjiCard(
      color: bg,
      borderColor: border,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(alertIcon(e.tier), color: color, size: 28),
              const SizedBox(width: MunjiSpace.md),
              Expanded(
                  child: Text(kind, style: MunjiText.h2.copyWith(color: color))),
            ],
          ),
          const SizedBox(height: MunjiSpace.sm),
          Text(t.when(e.at), style: MunjiText.body),
          if (advice != null) ...[
            const SizedBox(height: MunjiSpace.sm),
            Text(advice, style: MunjiText.h3.copyWith(color: color)),
          ],
        ],
      ),
    );
  }

  List<Widget> _body(AlertEvent e, DateTime now) {
    final kind = t.forCaregiver(e.kind, e.tier, widget.firstName);
    const gap = SizedBox(height: MunjiSpace.lg);
    final advice = e.isPatientOk ? null : t.advice(e.tier);
    final head = _head(e, kind, advice);
    if (e.isTech) return [head];

    final ack = e.ack;
    final status = Semantics(
      liveRegion: true,
      child: Text(_status(e, t, widget.uid, now), style: MunjiText.h3),
    );
    if (e.isPatientOk) return [head, ..._strip(e), gap, status];

    final tookIt = _ackReply?.ack?.by;
    final ambulance = e.ambulance;
    return [
      head,
      ..._strip(e),
      gap,
      status,
      if (ack != null && tookIt != null && tookIt != widget.uid)
        Text(t.ackedBefore(ack.byName), style: MunjiText.body),
      if (_actionFailed) ...[gap, MunjiError(t.actionFailed)],
      if (ambulance != null) ...[
        gap,
        Text(ambulanceLine(e, t, uid: widget.uid)!, style: MunjiText.h3),
      ] else if (e.asksAmbulance(now)) ...[
        gap,
        MunjiCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(t.askAmbulance, style: MunjiText.h3),
              const SizedBox(height: MunjiSpace.md),
              Row(
                children: [
                  for (final called in [true, false]) ...[
                    if (!called) const SizedBox(width: MunjiSpace.md),
                    Expanded(
                      child: OutlinedButton(
                        onPressed: _busy ? null : () => _ambulance(called),
                        style: OutlinedButton.styleFrom(
                            minimumSize: const Size.fromHeight(56)),
                        child: Text(called ? t.yes : t.no,
                            style: MunjiText.h3
                                .copyWith(color: MunjiColors.blue)),
                      ),
                    ),
                  ],
                ],
              ),
            ],
          ),
        ),
      ],
    ];
  }

  Widget _actions(AlertEvent e) => MunjiActionZone(
        children: [
          if (_callFailed)
            Text(SosStrings(widget.isArabic).callFailed,
                textAlign: TextAlign.center,
                style:
                    MunjiText.alertBody.copyWith(color: MunjiColors.attention)),
          AmbulanceButton(isArabic: widget.isArabic, onPressed: _call),
          if (e.ack == null && !e.isClosed)
            MunjiBigButton(
                text: t.onMyWay,
                icon: Icons.check_rounded,
                kind: MunjiButtonKind.tonal,
                onPressed: _busy ? null : _ack),
        ],
      );

}
