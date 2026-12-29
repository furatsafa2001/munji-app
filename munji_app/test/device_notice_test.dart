// The patient's patch notification (dec27, part 1): check_patch while the
// app is away gives one ordinary notification on its own channel, and no
// alert screen. Every other alert is as before.
//
// Above each test: what it should do, written before the first run. Below
// the expectation: what the run gave.

import 'dart:async';

import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart'
    show
        AndroidFlutterLocalNotificationsPlugin,
        AndroidNotificationCategory,
        Importance,
        Priority;
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/l10n/alert_strings.dart';
import 'package:munji_app/screens/patient_alert_screen.dart';
import 'package:munji_app/services/alert_notifier.dart';
import 'package:munji_app/services/alert_service.dart';
import 'package:munji_app/services/sos_service.dart';
import 'package:munji_app/theme/munji_theme.dart';
import 'package:munji_app/widgets/sos_bar.dart';

const _patient = 'patient1';

class _Feed implements PatientAlertFeed {
  final controller = StreamController<PatientAlert>.broadcast(sync: true);
  final state = ValueNotifier(SosSendState.sent);
  @override
  Stream<PatientAlert> alerts(String patientId) => controller.stream;
  @override
  ValueListenable<SosSendState> stateOf(String eventId) => state;
}

class _Alerts implements AlertNotifier {
  final shown = <PatientAlert>[];
  int cleared = 0;
  @override
  Future<void> askPermission() async {}
  @override
  Future<void> show(PatientAlert alert, {required bool isArabic}) async =>
      shown.add(alert);
  @override
  Future<void> clear() async => cleared++;
  @override
  set onPressed(void Function(PatientAlert)? listener) {}
}

class _Device implements DeviceNotifier {
  final shown = <(PatientAlert, bool)>[];
  @override
  Future<void> show(PatientAlert alert, {required bool isArabic}) async =>
      shown.add((alert, isArabic));
}

void main() {
  late _Feed feed;
  late _Alerts alerts;
  late _Device device;
  late DateTime now;

  setUp(() {
    PatientAlertFeed.instance = feed = _Feed();
    AlertNotifier.instance = alerts = _Alerts();
    DeviceNotifier.instance = device = _Device();
    AlertActions.instance =
        CallableAlertActions(call: (name, request) async => {'status': 'sent'});
    SosBar.screenOpen.value = false;
    now = DateTime.now();
  });

  PatientAlert alert(String kind, {String id = 'e1'}) => PatientAlert(
      eventId: id,
      patientId: _patient,
      kind: kind,
      tier: alertKinds[kind]!.tier,
      detectedAt: now);

  Future<void> settle(WidgetTester w) async {
    for (var i = 0; i < 6; i++) {
      await w.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> pass(WidgetTester w, int seconds) async {
    for (var i = 0; i < seconds; i++) {
      now = now.add(const Duration(seconds: 1));
      await w.pump(const Duration(seconds: 1));
    }
    await w.pump();
  }

  Future<void> host(WidgetTester w, {bool ar = true}) async {
    final db = FakeFirebaseFirestore();
    await db.doc('users/$_patient').set({
      'patient': {
        'caregiverIds': ['c1']
      }
    });
    w.view.physicalSize = const Size(360, 740);
    w.view.devicePixelRatio = 1;
    addTearDown(w.view.reset);
    final locale = Locale(ar ? 'ar' : 'en');
    await w.pumpWidget(MaterialApp(
      theme: munjiTheme(locale),
      locale: locale,
      supportedLocales: const [Locale('ar'), Locale('en')],
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      home: PatientAlertHost(
        patientId: _patient,
        isArabic: ar,
        call: () async => true,
        watch: SosWatch(db: db),
        now: () => now,
        child: const Scaffold(body: Text('home')),
      ),
    ));
    await settle(w);
  }

  void lifecycle(WidgetTester w, List<AppLifecycleState> states) {
    for (final s in states) {
      w.binding.handleAppLifecycleStateChanged(s);
    }
  }

  Future<void> comeBack(WidgetTester w) async {
    lifecycle(w, const [
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]);
    await settle(w);
  }

  void leave(WidgetTester w) => lifecycle(w, const [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
      ]);

  Future<void> raise(WidgetTester w, PatientAlert a) async {
    feed.controller.add(a);
    await settle(w);
  }

  final alertScreen = find.byType(PatientAlertScreen, skipOffstage: false);

  // D1: check_patch while paused → one notification on the device channel
  // with the patient's text, none on the alerts' channel, and no alert
  // screen when the app comes back. Coming back clears the notifications.
  // Result: passed on the first run (27 Dec 2026).
  testWidgets('D1 check_patch while away: one device notification, no screen',
      (w) async {
    await host(w);
    await comeBack(w);
    final cleared = alerts.cleared;
    leave(w);
    await raise(w, alert('check_patch', id: 'p1'));
    expect([for (final (a, ar) in device.shown) (a.eventId, ar)], [('p1', true)]);
    expect(deviceNoticeText(device.shown.single.$1, isArabic: true),
        'تأكد من اللاصقة وقرّب جوالك');
    expect(deviceNoticeText(device.shown.single.$1, isArabic: false),
        'Check your patch and keep your phone close');
    expect(alerts.shown, isEmpty);
    await comeBack(w);
    expect(alerts.cleared, cleared + 1);
    expect(alertScreen, findsNothing);
    expect(find.text('home'), findsOneWidget);
  });

  // D2: the same eventId twice → one notification; a new eventId → a second.
  // Result: passed on the first run (27 Dec 2026).
  testWidgets('D2 the same check_patch twice: one notification', (w) async {
    await host(w);
    leave(w);
    await raise(w, alert('check_patch', id: 'p1'));
    await raise(w, alert('check_patch', id: 'p1'));
    expect(device.shown, hasLength(1));
    await raise(w, alert('check_patch', id: 'p2'));
    expect([for (final (a, _) in device.shown) a.eventId], ['p1', 'p2']);
  });

  // D3: check_patch while the app is on the screen → no notification.
  // Result: passed on the first run (27 Dec 2026).
  testWidgets('D3 check_patch on the screen: none', (w) async {
    await host(w);
    await comeBack(w);
    await raise(w, alert('check_patch', id: 'p1'));
    expect(device.shown, isEmpty);
    expect(alerts.shown, isEmpty);
    expect(alertScreen, findsNothing);
  });

  // D4: poor_signal while paused → nothing on either channel; the other
  // device notices too.
  // Result: passed on the first run (27 Dec 2026).
  testWidgets('D4 poor_signal and the other device notices: none', (w) async {
    await host(w);
    leave(w);
    for (final kind in [
      'poor_signal',
      'small_signal',
      'small_signal_persistent',
      'monitoring_restart',
      'monitoring_stopped',
    ]) {
      expect(alertKinds[kind]?.tier, AlertTier.tech, reason: kind);
      await raise(w, alert(kind, id: kind));
    }
    expect(device.shown, isEmpty);
    expect(alerts.shown, isEmpty);
    await comeBack(w);
    expect(alertScreen, findsNothing);
  });

  // D5: an urgent alert while paused → as before: the alerts' notification
  // (not the device one), and the alert screen when the app comes back.
  // Result: passed on the first run (27 Dec 2026).
  testWidgets('D5 an urgent alert while away: as before', (w) async {
    await host(w);
    leave(w);
    await raise(w, alert('pause', id: 'u1'));
    expect([for (final a in alerts.shown) a.eventId], ['u1']);
    expect(device.shown, isEmpty);
    await comeBack(w);
    expect(alertScreen, findsOneWidget);
    await pass(w, 31);
  });

  // D6: on Android the device notification is on munji_device ("تنبيهات
  // الجهاز"), default importance and priority, no alarm category, no
  // payload, an id that clear() takes; munji_alerts is unchanged (max,
  // alarm).
  // Result: passed on the first run (27 Dec 2026).
  testWidgets('D6 the device channel: munji_device, default, not an alarm',
      (w) async {
    final d = deviceNotificationDetails(isArabic: true).android!;
    expect(d.channelId, 'munji_device');
    expect(d.channelName, 'تنبيهات الجهاز');
    expect(deviceNotificationDetails(isArabic: false).android!.channelName,
        'Device alerts');
    expect(d.importance, Importance.defaultImportance);
    expect(d.priority, Priority.defaultPriority);
    expect(d.category, isNull);
    final a = alertNotificationDetails(isArabic: true).android!;
    expect(a.channelId, 'munji_alerts');
    expect(a.importance, Importance.max);
    expect(a.category, AndroidNotificationCategory.alarm);

    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    try {
      AndroidFlutterLocalNotificationsPlugin.registerWith();
      const channel = MethodChannel('dexterous.com/flutter/local_notifications');
      final calls = <MethodCall>[];
      final m = w.binding.defaultBinaryMessenger;
      m.setMockMethodCallHandler(channel, (c) async {
        calls.add(c);
        return c.method == 'initialize' ? true : null;
      });
      addTearDown(() => m.setMockMethodCallHandler(channel, null));

      await PluginDeviceNotifier().show(alert('check_patch', id: 'p1'), isArabic: true);
      final args = calls.lastWhere((c) => c.method == 'show').arguments as Map;
      expect(args['id'], alertNotificationId('p1'));
      expect(args['id'], inInclusiveRange(alertIdFirst, alertIdLast));
      expect(args['title'], 'منجي');
      expect(args['body'], 'تأكد من اللاصقة وقرّب جوالك');
      expect(args['payload'], anyOf(isNull, ''));
      final android = args['platformSpecifics'] as Map;
      expect(android['channelId'], 'munji_device');
      expect(android['channelName'], 'تنبيهات الجهاز');
      expect(android['importance'], 3);
      expect(android['priority'], 0);
      expect(android['category'], isNull);
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });
}
