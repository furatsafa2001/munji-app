import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

import 'med_doses.dart' show medPayloadOf, medTakenAction;

/// The one start of the notification plugin. It is a single object for the
/// whole app and keeps only the last callback it was given, so the medicine
/// reminders and the alerts start it here, together.
class LocalNotifications {
  LocalNotifications._();

  static final plugin = FlutterLocalNotificationsPlugin();

  /// The payload of a notification the person pressed while the app was
  /// running: a patient's alert (alert_notifier.dart).
  static void Function(String payload)? onPressed;

  /// Asked before the others: a medicine reminder ("type": "med"), pressed
  /// or its "أخذته" / "Taken" (actionId med_taken). See MedsOpener.
  static Future<void> Function(String payload, String? actionId)? onMedPressed;

  /// The iOS category of a reminder, with its "Taken" action in the
  /// language of the reminder. Registered at the start, below.
  static String medCategory(bool isArabic) => isArabic ? 'munji_med_ar' : 'munji_med_en';

  static DarwinNotificationCategory _medCategory(bool isArabic) =>
      DarwinNotificationCategory(medCategory(isArabic), actions: [
        DarwinNotificationAction.plain(
          medTakenAction,
          isArabic ? 'أخذته' : 'Taken',
          options: const {DarwinNotificationActionOption.foreground},
        ),
      ]);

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
        settings: InitializationSettings(
          android: const AndroidInitializationSettings('ic_med_reminder'),
          // asked when it is needed, not at launch
          iOS: DarwinInitializationSettings(
            requestAlertPermission: false,
            requestBadgePermission: false,
            requestSoundPermission: false,
            notificationCategories: [_medCategory(true), _medCategory(false)],
          ),
        ),
        onDidReceiveNotificationResponse: (r) {
          final payload = r.payload;
          if (payload == null || payload.isEmpty) return;
          if (medPayloadOf(payload) != null) {
            unawaited(onMedPressed?.call(payload, r.actionId));
            return;
          }
          if (onPushPressed?.call(payload) ?? false) return;
          onPressed?.call(payload);
        },
      );

  static bool get isAndroid =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
  static bool get isIos =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;
}
