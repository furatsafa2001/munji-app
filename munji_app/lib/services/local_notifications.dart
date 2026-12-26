import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

/// The one start of the notification plugin. It is a single object for the
/// whole app and keeps only the last callback it was given, so the medicine
/// reminders and the alerts start it here, together.
class LocalNotifications {
  LocalNotifications._();

  static final plugin = FlutterLocalNotificationsPlugin();

  /// The payload of a notification the person pressed while the app was
  /// running. Medicine reminders have none.
  static void Function(String payload)? onPressed;

  /// Asked first: a caregiver's push of a patient's alert, shown by the app
  /// while it was open (alert_push.dart). True when it was one, and then
  /// [onPressed] is not called.
  static bool Function(String payload)? onPushPressed;

  static Future<void>? _ready;

  static Future<void> prepare() => _ready ??= _start().catchError((Object e) {
        _ready = null; // the next call tries again
        throw e;
      });

  static Future<void> _start() => plugin.initialize(
        settings: const InitializationSettings(
          android: AndroidInitializationSettings('ic_med_reminder'),
          // asked when it is needed, not at launch
          iOS: DarwinInitializationSettings(
            requestAlertPermission: false,
            requestBadgePermission: false,
            requestSoundPermission: false,
          ),
        ),
        onDidReceiveNotificationResponse: (r) {
          final payload = r.payload;
          if (payload == null || payload.isEmpty) return;
          if (onPushPressed?.call(payload) ?? false) return;
          onPressed?.call(payload);
        },
      );

  static bool get isAndroid =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
  static bool get isIos =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;
}
