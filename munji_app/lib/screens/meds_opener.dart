import 'dart:async';

import 'package:flutter/material.dart';
import 'package:timezone/timezone.dart' as tz;

import '../services/account_service.dart' show authErrorMessage;
import '../services/link_service.dart';
import '../services/local_notifications.dart';
import '../services/med_alarms.dart';
import '../services/med_doses.dart';
import '../widgets/open_screen.dart';
import '../widgets/with_sos.dart';
import 'meds_screen.dart';

// Opening the medicines from a notification (dec27, part 3). The patient's
// tab bar (patient_shell.dart) is not changed here: the list opens as a page
// over it. Both open with openScreen: one page for a quick double press,
// and on the patient's side the SOS bar under it, as on every page the
// patient opens.

/// The notification that started the app, as (payload, actionId).
typedef LaunchResponse = Future<(String, String?)?> Function();

Future<(String, String?)?> _pluginLaunch() async {
  if (!LocalNotifications.isAndroid && !LocalNotifications.isIos) return null;
  await LocalNotifications.prepare();
  final d = await LocalNotifications.plugin.getNotificationAppLaunchDetails();
  final r = d?.notificationResponse;
  final payload = r?.payload;
  if (d?.didNotificationLaunchApp != true || payload == null) return null;
  return (payload, r?.actionId);
}

/// The patient's phone: a medicine reminder pressed opens the medicines;
/// its "أخذته" / "Taken" records the dose first and says "انسجلت" /
/// "Marked as taken". Also when that press started the app.
class MedsOpener extends StatefulWidget {
  const MedsOpener({
    super.key,
    required this.patientId,
    required this.isArabic,
    required this.child,
    this.alarms,
    this.doses,
    this.zone,
    this.now,
    this.launch = _pluginLaunch,
  });

  final String patientId;
  final bool isArabic;
  final Widget child;

  /// For tests; the app uses Firestore, the phone's clock and the plugin.
  final MedAlarmRepository? alarms;
  final MedDoseRepository? doses;
  final tz.Location? zone;
  final DateTime Function()? now;
  final LaunchResponse launch;

  @override
  State<MedsOpener> createState() => _MedsOpenerState();
}

class _MedsOpenerState extends State<MedsOpener> {
  late final MedAlarmRepository _alarms = widget.alarms ?? MedAlarmRepository();
  late final MedDoseRepository _doses =
      widget.doses ?? MedDoseRepository(db: _alarms.db);
  bool _open = false;

  /// A context under the [PatientSide] this opener puts around the tabs:
  /// PatientShell marks only its own subtree, which is below this one.
  BuildContext? _inside;

  bool get ar => widget.isArabic;

  @override
  void initState() {
    super.initState();
    LocalNotifications.onMedPressed = pressed;
    unawaited(_readLaunch());
  }

  @override
  void dispose() {
    if (LocalNotifications.onMedPressed == pressed) {
      LocalNotifications.onMedPressed = null;
    }
    super.dispose();
  }

  Future<void> _readLaunch() async {
    try {
      final r = await widget.launch();
      if (r != null && medPayloadOf(r.$1) != null) await pressed(r.$1, r.$2);
    } catch (e) {
      debugPrint('[meds] launch: ${e.runtimeType}');
    }
  }

  /// A reminder of this patient was pressed, or its "Taken".
  Future<void> pressed(String payload, String? actionId) async {
    final p = medPayloadOf(payload);
    if (p == null || p.patientId != widget.patientId || !mounted) return;
    String? said;
    if (actionId == medTakenAction) {
      try {
        final zone = widget.zone ??
            await patientZone(patientId: widget.patientId, own: true);
        final now = tz.TZDateTime.from((widget.now ?? DateTime.now)(), zone);
        await _doses.markTaken(
          patientId: widget.patientId,
          medKey: p.medKey,
          at: lastAt(now, p.hour, p.minute),
          uid: widget.patientId,
          role: 'patient',
        );
        said = ar ? 'انسجلت' : 'Marked as taken';
      } catch (e) {
        said = authErrorMessage(e, ar);
      }
    }
    if (!mounted) return;
    _show();
    if (said != null) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          SnackBar(content: Text(said, style: const TextStyle(fontSize: 15))));
    }
  }

  void _show() {
    final inside = _inside;
    if (_open || inside == null || !inside.mounted) return;
    _open = true;
    openScreen<void>(
      inside,
      (_) => MedsScreen(
        isArabic: ar,
        showBack: true,
        repository: _alarms,
        uid: widget.patientId,
        doses: _doses,
        zone: widget.zone,
        now: widget.now,
      ),
      rootNavigator: true,
    ).whenComplete(() => _open = false);
  }

  @override
  Widget build(BuildContext context) => PatientSide(
        isArabic: ar,
        child: Builder(builder: (inside) {
          _inside = inside;
          return widget.child;
        }),
      );
}

/// The caregiver's phone: the push of a missed dose ([medsToOpen], set by
/// AlertPush) opens that patient's medicines, from any tab. The name comes
/// from the caregiver's links, as on the patient's own page.
class CaregiverMedsOpener extends StatefulWidget {
  const CaregiverMedsOpener({
    super.key,
    required this.uid,
    required this.isArabic,
    required this.child,
    this.links,
    this.alarms,
    this.doses,
    this.zone,
    this.now,
  });

  final String uid;
  final bool isArabic;
  final Widget child;

  /// For tests; the app uses LinkService and Firestore.
  final Stream<List<CareLink>> Function()? links;
  final MedAlarmRepository? alarms;
  final MedDoseRepository? doses;
  final tz.Location? zone;
  final DateTime Function()? now;

  @override
  State<CaregiverMedsOpener> createState() => _CaregiverMedsOpenerState();
}

class _CaregiverMedsOpenerState extends State<CaregiverMedsOpener> {
  StreamSubscription<List<CareLink>>? _sub;
  Timer? _retry;
  List<CareLink>? _links;

  bool get ar => widget.isArabic;

  @override
  void initState() {
    super.initState();
    _listen();
    medsToOpen.addListener(_asked);
  }

  @override
  void dispose() {
    medsToOpen.removeListener(_asked);
    medsToOpen.value = null; // not for whoever signs in next
    _retry?.cancel();
    _sub?.cancel();
    super.dispose();
  }

  void _listen() {
    _sub?.cancel();
    final links = widget.links ?? () => LinkService().forCaregiver(widget.uid);
    _sub = links().listen((l) {
      _links = l;
      _asked();
    }, onError: (Object e) {
      debugPrint('[meds] links: ${e.runtimeType}');
      _retry?.cancel();
      _retry = Timer(const Duration(seconds: 5), _listen);
    });
  }

  void _asked() {
    final patientId = medsToOpen.value;
    final links = _links;
    if (patientId == null || links == null) return; // the links will ask again
    // Not within a build or another listener's turn.
    scheduleMicrotask(() {
      if (!mounted || medsToOpen.value != patientId) return;
      medsToOpen.value = null;
      final link = links.where((l) => l.patientId == patientId).firstOrNull;
      if (link == null) return; // not linked (any more): nothing to open
      final name = link.patientName.isEmpty ? (ar ? 'المريض' : 'Patient') : link.patientName;
      openScreen<void>(
        context,
        (_) => MedsScreen(
          isArabic: ar,
          patientId: patientId,
          fullName: name,
          uid: widget.uid,
          repository: widget.alarms,
          doses: widget.doses,
          zone: widget.zone,
          now: widget.now,
        ),
        rootNavigator: true,
      );
    });
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
