import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

import '../l10n/alert_strings.dart';
import 'alert_service.dart';
import 'local_notifications.dart';

/// Tells the patient about an alert while the app is not on the screen. A
/// local notification: no server is involved.
abstract interface class AlertNotifier {
  static AlertNotifier instance = PluginAlertNotifier();

  /// iOS shows nothing until the patient has agreed. (Android asks when
  /// monitoring starts, see BackgroundMonitor.)
  Future<void> askPermission();

  Future<void> show(PatientAlert alert, {required bool isArabic});

  /// Takes the alert notifications away, never a medicine reminder.
  Future<void> clear();

  /// Told of each alert whose notification is pressed, also the one that
  /// started the app. One listener; null to stop.
  set onPressed(void Function(PatientAlert alert)? listener);
}

/// The ids of the alert notifications: under the medicines' (from 2^30) and
/// away from the monitoring notification (4101).
const int alertIdFirst = 1 << 29;
const int alertIdLast = (1 << 30) - 1;

/// The same id for the same alert in every run of the app.
int alertNotificationId(String eventId) {
  var h = 0;
  for (final c in eventId.codeUnits) {
    h = (h * 31 + c) & 0x1FFFFFFF;
  }
  return alertIdFirst + h;
}

/// The whole alert, so that pressing works after the app was closed.
String alertPayload(PatientAlert a) => jsonEncode({
      'type': 'alert',
      'eventId': a.eventId,
      'patientId': a.patientId,
      'kind': a.kind,
      'tier': a.tier.name,
      'detectedAt': a.detectedAt.millisecondsSinceEpoch,
    });

PatientAlert? alertFromPayload(String payload) {
  try {
    return switch (jsonDecode(payload)) {
      {
        'type': 'alert',
        'eventId': final String id,
        'patientId': final String patient,
        'kind': final String kind,
        'tier': final String tier,
        'detectedAt': final int at,
      } =>
        PatientAlert(
          eventId: id,
          patientId: patient,
          kind: kind,
          tier: AlertTier.parse(tier) ?? AlertTier.urgent,
          detectedAt: DateTime.fromMillisecondsSinceEpoch(at),
        ),
      _ => null,
    };
  } on FormatException {
    return null;
  }
}

/// Its own channel, apart from the medicines', so that switching those off
/// leaves the alerts on.
NotificationDetails alertNotificationDetails({required bool isArabic}) {
  final t = AlertStrings(isArabic);
  return NotificationDetails(
    android: AndroidNotificationDetails(
      'munji_alerts',
      t.channel,
      icon: 'ic_alert',
      importance: Importance.max,
      priority: Priority.max,
      category: AndroidNotificationCategory.alarm,
      // readable on the lock screen
      visibility: NotificationVisibility.public,
      styleInformation: BigTextStyleInformation(t.notification),
    ),
    iOS: const DarwinNotificationDetails(
        presentBanner: true, presentList: true, presentSound: true),
  );
}

/// A device notice for the patient while the app is not on the screen:
/// check_patch only (patient_alert_screen.dart). An ordinary notification,
/// not an alarm; pressing it only opens the app.
abstract interface class DeviceNotifier {
  static DeviceNotifier instance = PluginDeviceNotifier();

  Future<void> show(PatientAlert alert, {required bool isArabic});
}

/// The patient's own text of the notice, as alertKinds has it.
String deviceNoticeText(PatientAlert a, {required bool isArabic}) {
  final k = alertKinds[a.kind];
  if (k == null) return AlertStrings(isArabic).appName;
  return isArabic ? k.patientAr : k.patientEn;
}

/// Its own channel, `munji_device`, at the default level: quieter than the
/// alerts' (munji_alerts), and not switched off with the medicines'.
NotificationDetails deviceNotificationDetails(
    {required bool isArabic, String? body}) {
  final t = AlertStrings(isArabic);
  return NotificationDetails(
    android: AndroidNotificationDetails(
      'munji_device',
      t.deviceChannel,
      icon: 'ic_alert',
      importance: Importance.defaultImportance,
      priority: Priority.defaultPriority,
      styleInformation: body == null ? null : BigTextStyleInformation(body),
    ),
    iOS: const DarwinNotificationDetails(
        presentBanner: true, presentList: true, presentSound: true),
  );
}

class PluginDeviceNotifier implements DeviceNotifier {
  static bool get _supported =>
      LocalNotifications.isAndroid || LocalNotifications.isIos;

  final _plugin = LocalNotifications.plugin;

  /// The alert's own id, among the alerts' ids: one per notice, and the
  /// patient's AlertNotifier.clear takes it away when the app is back. No
  /// payload, so pressing it opens no alert screen.
  @override
  Future<void> show(PatientAlert alert, {required bool isArabic}) async {
    if (!_supported) return;
    await LocalNotifications.prepare();
    final body = deviceNoticeText(alert, isArabic: isArabic);
    await _plugin.show(
      id: alertNotificationId(alert.eventId),
      title: AlertStrings(isArabic).appName,
      body: body,
      notificationDetails: deviceNotificationDetails(isArabic: isArabic, body: body),
    );
  }
}

class PluginAlertNotifier implements AlertNotifier {
  static bool get _supported =>
      LocalNotifications.isAndroid || LocalNotifications.isIos;

  final _plugin = LocalNotifications.plugin;
  void Function(PatientAlert)? _listener;
  bool _launchRead = false;

  @override
  Future<void> askPermission() async {
    if (!LocalNotifications.isIos) return;
    await LocalNotifications.prepare();
    await _plugin
        .resolvePlatformSpecificImplementation<
            IOSFlutterLocalNotificationsPlugin>()
        ?.requestPermissions(alert: true, sound: true);
  }

  @override
  Future<void> show(PatientAlert alert, {required bool isArabic}) async {
    if (!_supported) return;
    await LocalNotifications.prepare();
    final t = AlertStrings(isArabic);
    await _plugin.show(
      id: alertNotificationId(alert.eventId),
      title: t.appName,
      body: t.notification,
      notificationDetails: alertNotificationDetails(isArabic: isArabic),
      payload: alertPayload(alert),
    );
  }

  @override
  Future<void> clear() async {
    if (!_supported) return;
    await LocalNotifications.prepare();
    for (final n in await _plugin.getActiveNotifications()) {
      final id = n.id;
      if (id != null && id >= alertIdFirst && id <= alertIdLast) {
        await _plugin.cancel(id: id);
      }
    }
  }

  @override
  set onPressed(void Function(PatientAlert alert)? listener) {
    _listener = listener;
    LocalNotifications.onPressed = listener == null ? null : _pressed;
    if (listener != null && _supported) _readLaunch();
  }

  void _pressed(String payload) {
    final a = alertFromPayload(payload);
    if (a != null) _listener?.call(a);
  }

  /// The notification that started the app, once per run.
  Future<void> _readLaunch() async {
    if (_launchRead) return;
    _launchRead = true;
    try {
      await LocalNotifications.prepare();
      final d = await _plugin.getNotificationAppLaunchDetails();
      final payload = d?.notificationResponse?.payload;
      if (d?.didNotificationLaunchApp == true && payload != null) {
        _pressed(payload);
      }
    } catch (e) {
      debugPrint('[alert] launch: $e');
    }
  }
}
