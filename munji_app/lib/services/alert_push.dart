import 'dart:async';
import 'dart:convert';

import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

import '../l10n/alert_strings.dart';
import 'alert_notifier.dart' show alertNotificationId;
import 'alert_service.dart';
import 'local_notifications.dart';
import 'med_doses.dart' show openMeds;

// A caregiver's pushes of a patient's alerts (task 10, part 3). The server
// sends them (functions/src/alertPush.js); here they are opened, and shown
// while the app is open, since FCM shows nothing on Android then. Also the
// push of a missed dose (functions/src/medPush.js), which opens that
// patient's medicines.

/// What the server puts in `data.type`.
const alertPushType = 'munji_alert';

/// The alert a push is about, or null for any other message.
AlertRef? alertRefOf(Map<String, dynamic> data) {
  final patientId = data['patientId'];
  final eventId = data['eventId'];
  if (data['type'] != alertPushType ||
      patientId is! String ||
      eventId is! String ||
      patientId.isEmpty ||
      eventId.isEmpty) {
    return null;
  }
  return (patientId: patientId, eventId: eventId);
}

/// What the server puts in `data.type` of a missed dose.
const medPushType = 'munji_med';

/// The patient of a missed-dose push, or null for any other message.
String? medPatientOf(Map<String, dynamic> data) {
  final patientId = data['patientId'];
  return data['type'] == medPushType && patientId is String && patientId.isNotEmpty
      ? patientId
      : null;
}

String medPushPayload(String patientId) =>
    jsonEncode({'type': medPushType, 'patientId': patientId});

String? medPatientOfPayload(String payload) {
  try {
    final v = jsonDecode(payload);
    return v is Map<String, dynamic> ? medPatientOf(v) : null;
  } on FormatException {
    return null;
  }
}

/// What a push shown by the app carries, so that pressing it opens the
/// alert, also after the app was closed.
String alertPushPayload(AlertRef ref) => jsonEncode({
      'type': alertPushType,
      'patientId': ref.patientId,
      'eventId': ref.eventId,
    });

AlertRef? alertRefOfPayload(String payload) {
  try {
    final v = jsonDecode(payload);
    return v is Map<String, dynamic> ? alertRefOf(v) : null;
  } on FormatException {
    return null;
  }
}

/// An urgent or emergent alert, and the questions about it, ring like the
/// patient's alerts; a device notice or "the patient is fine" does not.
bool isHighPush(Map<String, dynamic> data) =>
    data['tier'] != 'tech' &&
    data['notice'] != 'tech' &&
    data['notice'] != 'patient_ok';

/// The notification of a push shown while the app is open: the alerts'
/// own channel, `munji_alerts`, as the patient's (alert_notifier.dart).
NotificationDetails alertPushDetails(
    {required bool isArabic, required bool high, required String body}) {
  final t = AlertStrings(isArabic);
  return NotificationDetails(
    android: AndroidNotificationDetails(
      'munji_alerts',
      t.channel,
      icon: 'ic_alert',
      importance: high ? Importance.max : Importance.defaultImportance,
      priority: high ? Priority.max : Priority.defaultPriority,
      category: high ? AndroidNotificationCategory.alarm : null,
      visibility: NotificationVisibility.public,
      styleInformation: BigTextStyleInformation(body),
    ),
    iOS: const DarwinNotificationDetails(
        presentBanner: true, presentList: true, presentSound: true),
  );
}

/// FCM, behind a small interface so tests can use a fake one.
abstract interface class AlertMessages {
  Future<RemoteMessage?> getInitialMessage();
  Stream<RemoteMessage> get onMessageOpenedApp;
  Stream<RemoteMessage> get onMessage;

  /// Android 13 and later show nothing without it; iOS asks too.
  Future<void> requestPermission();
}

class FirebaseAlertMessages implements AlertMessages {
  FirebaseMessaging get _fm => FirebaseMessaging.instance;

  @override
  Future<RemoteMessage?> getInitialMessage() => _fm.getInitialMessage();

  @override
  Stream<RemoteMessage> get onMessageOpenedApp =>
      FirebaseMessaging.onMessageOpenedApp;

  @override
  Stream<RemoteMessage> get onMessage => FirebaseMessaging.onMessage;

  @override
  Future<void> requestPermission() async {
    await _fm.requestPermission(alert: true, sound: true);
  }
}

/// Shows a push while the app is open, and makes the channel.
abstract interface class AlertPushShower {
  /// Before any push arrives, so FCM uses the channel when the app is
  /// closed: a channel that does not exist yet falls back to a quiet one.
  Future<void> prepare({required bool isArabic});

  Future<void> show(AlertRef ref,
      {required String title,
      required String body,
      required bool high,
      required bool isArabic});

  /// The push the app showed that started it, if one did.
  Future<String?> launchPayload();
}

/// Shows a missed-dose push while the app is open: normal priority, on the
/// alerts' channel. Apart from [AlertPushShower] so the alerts' stay as
/// they are.
abstract interface class MedPushShower {
  Future<void> showMed(String patientId,
      {required String title, required String body, required bool isArabic});
}

class PluginAlertPushShower implements AlertPushShower, MedPushShower {
  static bool get _supported =>
      LocalNotifications.isAndroid || LocalNotifications.isIos;

  final _plugin = LocalNotifications.plugin;

  @override
  Future<void> prepare({required bool isArabic}) async {
    if (!LocalNotifications.isAndroid) return;
    await LocalNotifications.prepare();
    await _plugin
        .resolvePlatformSpecificImplementation<
            AndroidFlutterLocalNotificationsPlugin>()
        ?.createNotificationChannel(AndroidNotificationChannel(
          'munji_alerts',
          AlertStrings(isArabic).channel,
          importance: Importance.max,
        ));
  }

  @override
  Future<void> show(AlertRef ref,
      {required String title,
      required String body,
      required bool high,
      required bool isArabic}) async {
    if (!_supported) return;
    await LocalNotifications.prepare();
    await _plugin.show(
      id: alertNotificationId(ref.eventId),
      title: title,
      body: body,
      notificationDetails:
          alertPushDetails(isArabic: isArabic, high: high, body: body),
      payload: alertPushPayload(ref),
    );
  }

  @override
  Future<void> showMed(String patientId,
      {required String title,
      required String body,
      required bool isArabic}) async {
    if (!_supported) return;
    await LocalNotifications.prepare();
    await _plugin.show(
      id: alertNotificationId('med:$patientId'),
      title: title,
      body: body,
      notificationDetails:
          alertPushDetails(isArabic: isArabic, high: false, body: body),
      payload: medPushPayload(patientId),
    );
  }

  @override
  Future<String?> launchPayload() async {
    if (!_supported) return null;
    await LocalNotifications.prepare();
    final d = await _plugin.getNotificationAppLaunchDetails();
    return d?.didNotificationLaunchApp == true
        ? d?.notificationResponse?.payload
        : null;
  }
}

/// Opens the alert of a pressed push, in each of the three cases: the app
/// was closed ([AlertMessages.getInitialMessage]), in the background
/// ([AlertMessages.onMessageOpenedApp]), or open (the app shows the push,
/// and pressing that opens it). Started on a caregiver's phone.
class AlertPush {
  AlertPush({
    AlertMessages? messages,
    AlertPushShower? shower,
    MedPushShower? medShower,
    void Function(String patientId, String eventId)? open,
    void Function(String patientId)? openMedicines,
    void Function(String message)? log,
  })  : _messagesOverride = messages,
        _showerOverride = shower,
        _medShowerOverride = medShower,
        _open = open ?? openAlert,
        _openMeds = openMedicines ?? openMeds,
        _log = log ?? debugPrint;

  static AlertPush? _instance;

  /// Made on first use, so nothing touches Firebase until it is needed.
  static AlertPush get instance => _instance ??= AlertPush();

  final AlertMessages? _messagesOverride;
  final AlertPushShower? _showerOverride;
  final MedPushShower? _medShowerOverride;
  final void Function(String, String) _open;
  final void Function(String) _openMeds;
  final void Function(String) _log;

  late final AlertMessages _messages =
      _messagesOverride ?? FirebaseAlertMessages();
  late final AlertPushShower _shower =
      _showerOverride ?? PluginAlertPushShower();
  late final MedPushShower _medShower = _medShowerOverride ??
      (_shower is MedPushShower ? _shower as MedPushShower : PluginAlertPushShower());

  final _subs = <StreamSubscription<RemoteMessage>>[];
  bool _started = false;
  bool _launchRead = false;
  bool _isArabic = true;

  /// Once per run; a second call only changes the language. Never throws.
  Future<void> start({required bool isArabic}) async {
    _isArabic = isArabic;
    if (_started) return;
    _started = true;
    LocalNotifications.onPushPressed = pressed;
    _subs
      ..add(_messages.onMessageOpenedApp.listen(_opened, onError: _error))
      ..add(_messages.onMessage.listen(_foreground, onError: _error));
    try {
      await _messages.requestPermission();
    } catch (e) {
      _error(e);
    }
    try {
      await _shower.prepare(isArabic: isArabic);
    } catch (e) {
      _error(e);
    }
    if (_launchRead) return;
    _launchRead = true;
    try {
      final initial = await _messages.getInitialMessage();
      if (initial != null) {
        _opened(initial);
      } else {
        final payload = await _shower.launchPayload();
        if (payload != null) pressed(payload);
      }
    } catch (e) {
      _error(e);
    }
  }

  /// Not a caregiver (any more): no more pushes are shown or opened.
  void stop() {
    if (!_started) return;
    _started = false;
    for (final s in _subs) {
      s.cancel();
    }
    _subs.clear();
    if (LocalNotifications.onPushPressed == pressed) {
      LocalNotifications.onPushPressed = null;
    }
  }

  /// A notification of the app was pressed. True when it was a push's.
  bool pressed(String payload) {
    final patient = medPatientOfPayload(payload);
    if (patient != null) {
      _log('[push] opened meds');
      _openMeds(patient);
      return true;
    }
    final ref = alertRefOfPayload(payload);
    if (ref == null) return false;
    _log('[push] opened ${ref.eventId}');
    _open(ref.patientId, ref.eventId);
    return true;
  }

  void _opened(RemoteMessage m) {
    final patient = medPatientOf(m.data);
    if (patient != null) {
      _log('[push] opened meds');
      _openMeds(patient);
      return;
    }
    final ref = alertRefOf(m.data);
    if (ref == null) return;
    _log('[push] opened ${ref.eventId}');
    _open(ref.patientId, ref.eventId);
  }

  Future<void> _foreground(RemoteMessage m) async {
    final n = m.notification;
    final t = AlertStrings(_isArabic);
    final patient = medPatientOf(m.data);
    if (patient != null) {
      try {
        await _medShower.showMed(patient,
            title: n?.title ?? t.appName, body: n?.body ?? '', isArabic: _isArabic);
        _log('[push] shown meds');
      } catch (e) {
        _error(e);
      }
      return;
    }
    final ref = alertRefOf(m.data);
    if (ref == null) return;
    try {
      await _shower.show(ref,
          title: n?.title ?? t.appName,
          body: n?.body ?? '',
          high: isHighPush(m.data),
          isArabic: _isArabic);
      _log('[push] shown ${ref.eventId}');
    } catch (e) {
      _error(e);
    }
  }

  /// Only the type: an error's message can carry a token.
  void _error(Object e) => _log('[push] failed: ${e.runtimeType}');
}
