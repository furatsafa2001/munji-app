import 'dart:async';
import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart'
    show AndroidFlutterLocalNotificationsPlugin;
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/ai/decision_layer.dart'
    show askPatientFirst, notifySeverity, vfvtDetail;
import 'package:munji_app/ai/rate_rules.dart' show notifyOfKind;
import 'package:munji_app/alert_demo.dart';
import 'package:munji_app/l10n/alert_strings.dart';
import 'package:munji_app/l10n/sos_strings.dart';
import 'package:munji_app/screens/caregiver_alerts_screen.dart';
import 'package:munji_app/screens/history_screen.dart' show RecordingScreen;
import 'package:munji_app/screens/patient_alert_screen.dart';
import 'package:munji_app/screens/sos_screen.dart';
import 'package:munji_app/services/alert_notifier.dart';
import 'package:munji_app/services/alert_service.dart';
import 'package:munji_app/services/history_data.dart';
import 'package:munji_app/services/link_service.dart';
import 'package:munji_app/services/med_reminders.dart';
import 'package:munji_app/services/sos_service.dart';
import 'package:munji_app/theme/munji_theme.dart';
import 'package:munji_app/widgets/dnd_card.dart';
import 'package:munji_app/widgets/sos_bar.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';

const _patient = 'patient1', _me = 'c1';

/// Every kind a source file makes an Alert of, with its severity and source.
/// Throws on an Alert whose kind it cannot tell, so none is missed.
Map<String, (String, String)> _kindsIn(String source) {
  final code = source.replaceAll(RegExp(r'//.*'), '');
  final out = <String, (String, String)>{};
  for (final m in RegExp(r"(?<![\w.])Alert\(\s*(?!this\b)(\w+(?:\.\w+)?)\s*,\s*"
          r"([^,]+?)\s*,\s*([^,]+?)\s*,\s*'([^']+)'")
      .allMatches(code)) {
    final kind = m[2]!, severity = m[3]!.replaceAll("'", '');
    if (kind == 'kind') {
      out['VF/VT'] = (severity, m[4]!);
    } else if (kind == 'sent.kind' || kind == 'f.kind') {
      // a rate finding that is sent: notifyOfKind has them all
      for (final e in notifyOfKind.entries) {
        out[e.key] = (notifySeverity[e.value]!, m[4]!);
      }
    } else {
      final names = RegExp(r"'([^']+)'").allMatches(kind);
      if (names.isEmpty) throw StateError('unknown kind: $kind');
      for (final n in names) {
        out[n[1]!] = (severity, m[4]!);
      }
    }
  }
  return out;
}

int _alertsIn(String source) => RegExp(r'(?<![\w.])Alert\((?!\s*\{?\s*this\b)')
    .allMatches(source.replaceAll(RegExp(r'//.*'), ''))
    .length;

class _Feed implements PatientAlertFeed {
  final controller = StreamController<PatientAlert>.broadcast(sync: true);
  final state = ValueNotifier(SosSendState.sent);
  @override
  Stream<PatientAlert> alerts(String patientId) => controller.stream;
  @override
  ValueListenable<SosSendState> stateOf(String eventId) => state;
}

/// The phone's notifications.
class _Notifier implements AlertNotifier {
  final shown = <PatientAlert>[];
  int cleared = 0, asked = 0;
  bool fails = false;
  void Function(PatientAlert)? press;

  @override
  Future<void> askPermission() async => asked++;
  @override
  Future<void> show(PatientAlert alert, {required bool isArabic}) async {
    if (fails) throw StateError('no notifications');
    shown.add(alert);
  }

  @override
  Future<void> clear() async => cleared++;
  @override
  set onPressed(void Function(PatientAlert)? listener) => press = listener;
}

/// The three functions: what was asked, and what the server answers.
class _Server {
  final requests = <(String, Map<String, Object>)>[];
  Object? answer;
  int failures = 0;
  Completer<void>? gate;

  Future<Object?> call(String name, Map<String, Object> request) async {
    requests.add((name, request));
    await gate?.future;
    if (failures > 0) {
      failures--;
      throw StateError('no server');
    }
    return answer;
  }
}

void main() {
  const t = AlertStrings(true);
  const sos = SosStrings(true);
  late _Feed feed;
  late _Server server;
  late _Notifier phone;
  late FakeFirebaseFirestore db;
  late DateTime now;
  late int dialled;

  setUp(() {
    PatientAlertFeed.instance = feed = _Feed();
    server = _Server();
    AlertNotifier.instance = phone = _Notifier();
    AlertActions.instance = CallableAlertActions(call: server.call);
    db = FakeFirebaseFirestore();
    now = DateTime.now();
    dialled = 0;
    alertToOpen.value = null;
    SosBar.screenOpen.value = false;
  });

  Future<bool> dial() async {
    dialled++;
    return true;
  }

  Future<void> show(WidgetTester w, Widget home,
      {bool ar = true, double scale = 1, Size size = const Size(360, 740)}) {
    w.view.physicalSize = size;
    w.view.devicePixelRatio = 1;
    addTearDown(w.view.reset);
    final locale = Locale(ar ? 'ar' : 'en');
    return w.pumpWidget(MaterialApp(
      theme: munjiTheme(locale),
      locale: locale,
      supportedLocales: const [Locale('ar'), Locale('en')],
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context)
            .copyWith(textScaler: TextScaler.linear(scale)),
        child: child!,
      ),
      home: home,
    ));
  }

  /// Time passes, on the phone's clock too, a second at a time.
  Future<void> pass(WidgetTester w, int seconds) async {
    for (var i = 0; i < seconds; i++) {
      now = now.add(const Duration(seconds: 1));
      await w.pump(const Duration(seconds: 1));
    }
    await w.pump();
  }

  Future<void> settle(WidgetTester w) async {
    for (var i = 0; i < 6; i++) {
      await w.pump(const Duration(milliseconds: 100));
    }
  }

  // ------------------------------------------------------------------ T1

  group('T1 kinds', () {
    final layer = File('lib/ai/decision_layer.dart').readAsStringSync();
    final worker = File('lib/ai/ai_worker.dart').readAsStringSync();

    test('every kind the AI can send has a text and the right tier', () {
      final kinds = {..._kindsIn(layer), ..._kindsIn(worker)};
      expect(kinds.length, greaterThanOrEqualTo(15));
      expect(kinds.keys, containsAll(askPatientFirst));
      kinds.forEach((kind, from) {
        final (severity, source) = from;
        final text = alertKinds[kind];
        expect(text, isNotNull, reason: 'no text for $kind');
        expect(
            text!.tier,
            source == 'device'
                ? AlertTier.tech
                : severity == 'critical'
                    ? AlertTier.emergent
                    : AlertTier.urgent,
            reason: kind);
      });
      for (final k in [...vfvtDetail.keys, 'sos']) {
        expect(alertKinds[k]?.tier, AlertTier.emergent, reason: k);
      }
      for (final k in askPatientFirst) {
        expect(alertKinds[k]?.tier, AlertTier.urgent, reason: k);
      }
    });

    test('no Alert in those files escapes the search', () {
      int found(String s) => RegExp(
              r"(?<![\w.])Alert\(\s*(?!this\b)\w+(?:\.\w+)?\s*,\s*[^,]+?\s*,\s*[^,]+?\s*,\s*'")
          .allMatches(s.replaceAll(RegExp(r'//.*'), ''))
          .length;
      expect(found(layer), _alertsIn(layer));
      expect(found(worker), _alertsIn(worker));
      expect(_kindsIn("$layer\nAlert(t, 'brand_new', 'info', 'device', '')"),
          contains('brand_new'));
      expect(() => _kindsIn("Alert(t, someKind, 'info', 'device', '')"),
          throwsStateError);
    });

    test('no medical name or code in a text; the name is filled in', () {
      for (final ar in [true, false]) {
        final s = AlertStrings(ar);
        alertKinds.forEach((kind, k) {
          for (final text in [
            s.forPatient(kind, k.tier),
            s.forCaregiver(kind, k.tier, 'خالد'),
          ]) {
            expect(text, isNotEmpty);
            expect(text, isNot(matches(RegExp('[{}_]|cardia|fibril|asystol'))));
          }
        });
        for (final tier in AlertTier.values) {
          expect(s.forPatient('not_known', tier), isNotEmpty);
        }
      }
      expect(t.forCaregiver('check_patch', AlertTier.tech, 'خالد'),
          'لاصقة خالد تحتاج تتأكد منها');
    });

    test('first names', () {
      expect(firstNameOf('خالد محمد'), 'خالد');
      expect(firstNameOf(' عبد الله محمد '), 'عبد الله');
      expect(firstNameOf(''), '');
    });
  });

  // --------------------------------------------------------- the patient

  PatientAlert alert(String kind, {String id = 'e1'}) => PatientAlert(
      eventId: id,
      patientId: _patient,
      kind: kind,
      tier: alertKinds[kind]!.tier,
      detectedAt: now);

  Future<void> patient(WidgetTester w,
      {bool ar = true,
      double scale = 1,
      Size size = const Size(360, 740)}) async {
    await db.doc('users/$_patient').set({
      'patient': {
        'caregiverIds': [_me]
      }
    });
    await show(
        w,
        PatientAlertHost(
          patientId: _patient,
          isArabic: ar,
          call: dial,
          watch: SosWatch(db: db),
          now: () => now,
          child: const Scaffold(body: Text('home')),
        ),
        ar: ar,
        scale: scale,
        size: size);
  }

  Future<void> raise(WidgetTester w, PatientAlert a) async {
    feed.controller.add(a);
    await settle(w);
  }

  void expectAlerted() {
    expect(find.text('تم تنبيه مرافقيك'), findsOneWidget);
    expect(find.text('اتصل بالإسعاف 997'), findsOneWidget);
    for (final (_, line) in sos.guidance) {
      expect(find.text(line), findsOneWidget);
    }
    expect(find.text(t.imFine), findsNothing);
  }

  testWidgets('T2 I am fine: one answer, and the right message', (w) async {
    var buzz = 0;
    w.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform, (m) async {
      if (m.method == 'HapticFeedback.vibrate') buzz++;
      return null;
    });
    addTearDown(() => w.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null));
    server.answer = {'status': 'patient_ok'};
    server.gate = Completer();
    await patient(w);
    await raise(w, alert('sustained_bradycardia'));
    expect(buzz, greaterThan(0));
    expect(find.text('قراءات قلبك تحتاج انتباه'), findsOneWidget);
    expect(find.text('اجلس في أقرب مكان'), findsOneWidget);
    expect(find.text('تحس بأي من هذي؟'), findsOneWidget);
    expect(find.text(t.secondsLeft(30)), findsOneWidget);
    await pass(w, 4);
    expect(find.text(t.secondsLeft(26)), findsOneWidget);
    await w.tap(find.text('أنا بخير'));
    await w.tap(find.text('أنا بخير'), warnIfMissed: false);
    await w.pump();
    expect(find.text(t.sendingAnswer), findsOneWidget); // not told yet
    server.gate!.complete();
    await w.pump();
    await w.pump();
    expect(
        find.text('تمام. بنبلغ مرافقك إن القراءات مو مثالية وإنك بخير. '
            'لو حسيت بشي، اضغط طوارئ.'),
        findsOneWidget);
    await pass(w, 40);
    expect(server.requests.single.$1, 'alert_patient_answer');
    expect(server.requests.single.$2, {'eventId': 'e1', 'answer': 'ok'});
    expect(dialled, 0);
    await w.tap(find.text(t.done));
    await settle(w);
    expect(find.text('home'), findsOneWidget);
  });

  for (final ar in [true, false]) {
    testWidgets('the question lists every symptom in order (${ar ? 'ar' : 'en'})',
        (w) async {
      final list = AlertStrings(ar).symptoms;
      expect([for (final (_, s) in list.take(2)) s], ar
          ? ['ألم أو ضغط في الصدر', 'ألم في الذراع أو الظهر أو الرقبة أو الفك']
          : ['Chest pain or pressure', 'Pain in the arm, back, neck or jaw']);
      expect(list, hasLength(7));
      expect({for (final (icon, _) in list) icon}, hasLength(7));
      await patient(w, ar: ar, size: const Size(360, 1400));
      await raise(w, alert('pause'));
      var y = 0.0;
      for (final (icon, s) in list) {
        final at = w.getCenter(find.text(s)).dy;
        expect(at, greaterThan(y), reason: s);
        expect(w.getCenter(find.byIcon(icon)).dy, moreOrLessEquals(at, epsilon: 1));
        y = at;
      }
      await pass(w, 31);
    });
  }

  testWidgets('T3 symptoms: sent once, and the alerted screen', (w) async {
    server.answer = {'status': 'sent'};
    await patient(w);
    await raise(w, alert('AF/AFL'));
    await w.tap(find.text('عندي أعراض'));
    await w.pump();
    await w.pump();
    expectAlerted();
    await pass(w, 40);
    expect(server.requests.single.$2, {'eventId': 'e1', 'answer': 'symptoms'});
    expect(dialled, 0); // a button here, never by itself
    await w.tap(find.text('اتصل بالإسعاف 997'));
    await w.pump();
    expect(dialled, 1);
    await db
        .doc('users/$_patient/events/e1')
        .set({'ack': {'by': _me, 'byName': 'فلان'}});
    await w.pump();
    await w.pump();
    expect(find.text('فلان استلم التنبيه'), findsOneWidget);
  });

  testWidgets('T4 no answer in 30 s: nothing sent, the alerted screen',
      (w) async {
    await patient(w);
    await raise(w, alert('pause'));
    await pass(w, 29);
    expect(find.text('أنا بخير'), findsOneWidget);
    await w.binding.handlePopRoute(); // back does not get rid of it
    await settle(w);
    expect(find.text('أنا بخير'), findsOneWidget);
    await pass(w, 1);
    expectAlerted();
    expect(server.requests, isEmpty);
  });

  testWidgets('T4 the app was away for longer than that', (w) async {
    await patient(w);
    final a = alert('pause');
    now = now.add(const Duration(minutes: 2));
    await raise(w, a);
    expectAlerted();
  });

  testWidgets('T4 not through to the server: says so, not "alerted"',
      (w) async {
    feed.state.value = SosSendState.failed;
    await patient(w);
    await raise(w, alert('pause'));
    await pass(w, 30);
    expect(find.text(sos.failed), findsOneWidget);
    expect(find.text(sos.sent), findsNothing);
    feed.state.value = SosSendState.sent;
    await w.pump();
    expectAlerted();
  });

  testWidgets('T5 the server says it was too late', (w) async {
    server.answer = {'status': 'sent'};
    await patient(w);
    await raise(w, alert('fast_narrow'));
    await w.tap(find.text('أنا بخير'));
    await w.pump();
    await w.pump();
    expectAlerted();
    expect(server.requests, hasLength(1));
  });

  testWidgets('T5 the answer never gets there: tried until time is over',
      (w) async {
    server.failures = 1000;
    await patient(w);
    await raise(w, alert('fast_narrow'));
    await w.tap(find.text('أنا بخير'));
    await pass(w, 35);
    expectAlerted();
    final tries = server.requests.length;
    expect(tries, greaterThan(5));
    await pass(w, 30);
    expect(server.requests, hasLength(tries));
  });

  testWidgets('an emergent alert: straight to the alerted screen', (w) async {
    await patient(w);
    await raise(w, alert('asystole'));
    expectAlerted();
    expect(dialled, 0);
    await w.tap(find.text(sos.close));
    await settle(w);
    expect(find.text('home'), findsOneWidget);
    await raise(w, alert('asystole')); // the same one again
    expect(find.text('home'), findsOneWidget);
    await raise(w, alert('check_patch', id: 'e2')); // no screen here
    expect(find.text('home'), findsOneWidget);
    await pass(w, 5);
  });

  testWidgets('two at once: one answer for both; an emergent one takes over',
      (w) async {
    server.answer = {'status': 'patient_ok'};
    await patient(w);
    await raise(w, alert('pause', id: 'a'));
    await raise(w, alert('AF/AFL', id: 'b'));
    expect(find.byType(PatientAlertScreen), findsOneWidget);
    await w.tap(find.text('أنا بخير'));
    await w.pump();
    await w.pump();
    expect([for (final r in server.requests) r.$2['eventId']], ['a', 'b']);
    await w.tap(find.text(t.done));
    await settle(w);

    await raise(w, alert('pause', id: 'c'));
    await raise(w, alert('VF/VT', id: 'd'));
    expect(find.byType(PatientAlertScreen), findsOneWidget);
    expectAlerted();
    expect(server.requests, hasLength(2));
    await pass(w, 5);
  });

  testWidgets('a second alert after the question closed asks again',
      (w) async {
    server.answer = {'status': 'patient_ok'};
    await patient(w);
    await raise(w, alert('pause', id: 'a'));
    await w.tap(find.text('أنا بخير'));
    await w.pump();
    await w.pump();
    // answered, its message still on the screen
    await raise(w, alert('AF/AFL', id: 'b'));
    expect(find.text(t.secondsLeft(30)), findsOneWidget);
    await w.tap(find.text('عندي أعراض'));
    await w.pump();
    await w.pump();
    expectAlerted();
    expect([for (final r in server.requests) r.$2], [
      {'eventId': 'a', 'answer': 'ok'},
      {'eventId': 'b', 'answer': 'symptoms'},
    ]);
    // and over the alerted screen
    await raise(w, alert('fast_narrow', id: 'c'));
    expect(find.text('أنا بخير'), findsOneWidget);
    await pass(w, 30); // no answer
    await raise(w, alert('pause', id: 'd'));
    expect(find.text('أنا بخير'), findsOneWidget);
    await pass(w, 31);
    expect(server.requests, hasLength(2));
  });

  testWidgets('a second alert while the first answer is on its way asks again',
      (w) async {
    server.answer = {'status': 'patient_ok'};
    server.gate = Completer();
    await patient(w);
    await raise(w, alert('pause', id: 'a'));
    await w.tap(find.text('أنا بخير'));
    await w.pump();
    await raise(w, alert('AF/AFL', id: 'b'));
    expect(find.text('أنا بخير'), findsOneWidget);
    server.gate!.complete();
    await w.pump();
    expect([for (final r in server.requests) r.$2['eventId']], ['a']);
    await pass(w, 31);
  });

  // ------------------------------------------ the app is not on the screen

  void leave(WidgetTester w) {
    for (final s in [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
    ]) {
      w.binding.handleAppLifecycleStateChanged(s);
    }
  }

  Future<void> comeBack(WidgetTester w) async {
    for (final s in [
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      w.binding.handleAppLifecycleStateChanged(s);
    }
    await settle(w);
  }

  testWidgets('T14 in the background: a notification, then the question',
      (w) async {
    await patient(w);
    await comeBack(w);
    final cleared = phone.cleared;
    leave(w);
    await raise(w, alert('pause', id: 'a'));
    await raise(w, alert('pause', id: 'a')); // the same one again
    await raise(w, alert('check_patch', id: 'x')); // not for this
    expect([for (final a in phone.shown) a.eventId], ['a']);
    await pass(w, 10);
    await raise(w, alert('AF/AFL', id: 'b')); // the question is still open
    expect(phone.shown, hasLength(2));
    await pass(w, 5);
    await comeBack(w);
    expect(phone.cleared, cleared + 1);
    expect(find.byType(PatientAlertScreen, skipOffstage: false), findsOneWidget);
    expect(find.text(t.secondsLeft(15)), findsOneWidget);
    phone.press!(phone.shown.first); // pressed: it is already up
    await settle(w);
    expect(find.byType(PatientAlertScreen, skipOffstage: false), findsOneWidget);

    server.answer = {'status': 'patient_ok'};
    await w.tap(find.text('أنا بخير'));
    await w.pump();
    await w.pump();
    expect([for (final r in server.requests) r.$2['eventId']], ['a', 'b']);
  });

  testWidgets('T14 in the background past its time: a later one still asks',
      (w) async {
    await patient(w);
    leave(w);
    await raise(w, alert('pause', id: 'a'));
    now = now.add(const Duration(seconds: 50)); // iOS: no timer ran
    await raise(w, alert('AF/AFL', id: 'b'));
    await comeBack(w);
    expect(find.text('أنا بخير'), findsOneWidget);
    await w.tap(find.text('عندي أعراض'));
    await w.pump();
    await w.pump();
    expect([for (final r in server.requests) r.$2['eventId']], ['b']);
    await w.tap(find.text(sos.close));
    await settle(w);
    expectAlerted(); // the first one, told to the caregivers
  });

  testWidgets('T14 an emergent one: the alerted screen; no notification works',
      (w) async {
    phone.fails = true;
    await patient(w);
    leave(w);
    await raise(w, alert('VF/VT'));
    await comeBack(w);
    expectAlerted();
    await pass(w, 5);
  });

  testWidgets('T14 on the screen: no notification', (w) async {
    await patient(w);
    await comeBack(w);
    await raise(w, alert('pause'));
    expect(phone.shown, isEmpty);
    await pass(w, 31);
  });

  testWidgets('T14 pressed after the app was closed: opens that alert',
      (w) async {
    await patient(w);
    phone.press!(PatientAlert(
        eventId: 'other',
        patientId: 'someone else',
        kind: 'pause',
        tier: AlertTier.urgent,
        detectedAt: now));
    await settle(w);
    expect(find.text('home'), findsOneWidget);
    final a = alertFromPayload(alertPayload(alert('sustained_tachycardia')))!;
    phone.press!(a);
    await settle(w);
    expect(find.text('أنا بخير'), findsOneWidget);
    await raise(w, a); // the outbox gives it again
    expect(find.byType(PatientAlertScreen, skipOffstage: false), findsOneWidget);
    await pass(w, 31);
    expectAlerted();
  });

  testWidgets('T14 on Android: its own channel, high, and pressing it',
      (w) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    try {
      AndroidFlutterLocalNotificationsPlugin.registerWith();
      const channel =
          MethodChannel('dexterous.com/flutter/local_notifications');
      final calls = <MethodCall>[];
      final a = alert('pause', id: 'a1');
      final m = w.binding.defaultBinaryMessenger;
      m.setMockMethodCallHandler(channel, (c) async {
        calls.add(c);
        return switch (c.method) {
          'initialize' => true,
          'getActiveNotifications' => [
              {'id': alertNotificationId('a1')},
              {'id': 4101}, // monitoring
              {'id': 1 << 30}, // a medicine
            ],
          'getNotificationAppLaunchDetails' => {
              'notificationLaunchedApp': true,
              'notificationResponse': {
                'notificationId': 1,
                'notificationResponseType': 0,
                'payload': alertPayload(a),
              },
            },
          _ => null,
        };
      });
      const zone = MethodChannel('flutter_timezone');
      m.setMockMethodCallHandler(zone, (_) async => 'Asia/Riyadh');
      addTearDown(() {
        m.setMockMethodCallHandler(channel, null);
        m.setMockMethodCallHandler(zone, null);
      });

      final notifier = PluginAlertNotifier();
      final pressed = <String>[];
      notifier.onPressed = (a) => pressed.add(a.eventId);
      await w.pump();
      await w.pump();
      expect(pressed, ['a1']); // it started the app

      await notifier.show(a, isArabic: true);
      final args = calls.lastWhere((c) => c.method == 'show').arguments as Map;
      expect(args['title'], 'منجي');
      expect(args['body'], 'قراءات قلبك تحتاج انتباه، افتح منجي');
      final android = args['platformSpecifics'] as Map;
      expect(android['channelId'], 'munji_alerts'); // not munji_medicines
      expect(android['importance'], 5);
      expect(android['priority'], 2);
      expect(android['icon'], 'ic_alert');

      // the medicines use the same plugin, and must not take the press away
      try {
        await PluginMedNotifier().prepare();
      } catch (_) {} // the time zone; the plugin was started before it
      expect(calls.where((c) => c.method == 'initialize'), hasLength(1));
      await m.handlePlatformMessage(
          channel.name,
          channel.codec.encodeMethodCall(
              MethodCall('didReceiveNotificationResponse', {
            'notificationId': args['id'],
            'notificationResponseType': 0,
            'payload': args['payload'],
          })),
          (_) {});
      expect(pressed, ['a1', 'a1']);

      await notifier.clear();
      expect([
        for (final c in calls)
          if (c.method == 'cancel') (c.arguments as Map)['id']
      ], [alertNotificationId('a1')]);
      notifier.onPressed = null;
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  test('notification ids stay out of the medicines', () {
    for (var i = 0; i < 1000; i++) {
      final id = alertNotificationId(SosAlert.create('p').eventId);
      expect(id, inInclusiveRange(alertIdFirst, alertIdLast));
    }
    expect(alertIdLast, lessThan(1 << 30));
    expect(alertFromPayload('not json'), isNull);
    expect(alertFromPayload('{"type":"other"}'), isNull);
  });

  testWidgets('nothing covers the SOS screen; it shows after', (w) async {
    await patient(w);
    SosBar.screenOpen.value = true;
    await raise(w, alert('VF/VT'));
    expect(find.byType(SosScreen), findsNothing);
    SosBar.screenOpen.value = false;
    await settle(w);
    expectAlerted();
    await pass(w, 5);
  });

  // ------------------------------------------------------- the caregiver

  Future<void> event(String id, String kind,
          {String patientId = _patient,
          Duration age = Duration.zero,
          String status = 'sent',
          Map<String, Object?> more = const {}}) =>
      db.doc('users/$patientId/events/$id').set({
        'kind': kind,
        'tier': alertKinds[kind]!.tier.name,
        'status': status,
        'createdAt': Timestamp.fromDate(now.subtract(age)),
        'detectedAt': Timestamp.fromDate(now.subtract(age)),
        ...more,
      });

  CareLink link(String id, String name) => CareLink(
      patientId: id,
      caregiverId: _me,
      patientName: name,
      caregiverName: '',
      relation: null,
      priority: 1,
      activatedAt: null);

  Future<void> list(WidgetTester w,
      {bool ar = true,
      double scale = 1,
      Size size = const Size(360, 1600)}) async {
    await show(
        w,
        CaregiverAlertsScreen(
          isArabic: ar,
          uid: _me,
          links: () => Stream.value(
              [link(_patient, 'خالد محمد'), link('patient2', 'نورة سعد')]),
          events: FirestoreAlertEvents(db: db),
          call: dial,
          now: () => now,
          history: HistoryRepository(db: db),
        ),
        ar: ar,
        scale: scale,
        size: size);
    await settle(w);
  }

  Future<void> open(WidgetTester w, String id) async {
    await list(w);
    openAlert(_patient, id);
    await settle(w);
    expect(find.byType(AlertScreen), findsOneWidget);
  }

  final ackButton = find.text('استلمت، أنا في الطريق');
  final question = find.text('هل اتصلت بالإسعاف؟');

  testWidgets('T6 I take it: sent once', (w) async {
    await event('e1', 'VF/VT');
    server.gate = Completer();
    server.answer = {
      'status': 'acknowledged',
      'ack': {'by': _me, 'byName': 'أنا', 'at': now.millisecondsSinceEpoch}
    };
    await open(w, 'e1');
    expect(find.text('خالد'), findsOneWidget); // the first name only
    expect(find.text('ما استلمه أحد للحين'), findsOneWidget);
    expect(find.text('اتصل بالإسعاف 997 فورًا'), findsOneWidget);
    await w.tap(ackButton);
    await w.tap(ackButton, warnIfMissed: false);
    await w.pump();
    await w.tap(ackButton, warnIfMissed: false);
    server.gate!.complete();
    await w.pump();
    await w.pump();
    expect(server.requests.single.$1, 'alert_ack');
    expect(server.requests.single.$2, {'patientId': _patient, 'eventId': 'e1'});
    expect(ackButton, findsNothing);
    expect(find.textContaining('استلمته أنت الساعة'), findsOneWidget);
    expect(find.textContaining('سبقك'), findsNothing);
    await w.tap(find.text('اتصل بالإسعاف 997'));
    await w.pump();
    expect(dialled, 1);
  });

  testWidgets('T6 someone was first: their name shows', (w) async {
    await event('e1', 'sustained_tachycardia');
    server.answer = {
      'status': 'acknowledged',
      'ack': {'by': 'c2', 'byName': 'فلان', 'at': now.millisecondsSinceEpoch}
    };
    await open(w, 'e1');
    expect(find.text('ننصح بمراجعة أقرب مستشفى'), findsOneWidget);
    await w.tap(ackButton);
    await w.pump();
    await w.pump();
    expect(find.text('سبقك فلان واستلم التنبيه'), findsOneWidget);
    expect(find.textContaining('فلان استلم الساعة'), findsOneWidget);
    expect(ackButton, findsNothing);
  });

  testWidgets('T6 someone takes it while this one looks; a failure', (w) async {
    await event('e1', 'WCT');
    server.failures = 1;
    await open(w, 'e1');
    await w.tap(ackButton);
    await w.pump();
    await w.pump();
    expect(find.text(t.actionFailed), findsOneWidget);
    expect(ackButton, findsOneWidget); // to try again
    await db.doc('users/$_patient/events/e1').update({
      'status': 'acknowledged',
      'ack': {'by': 'c2', 'byName': 'فلان', 'at': Timestamp.fromDate(now)}
    });
    await settle(w);
    expect(find.textContaining('فلان استلم الساعة'), findsOneWidget);
    expect(ackButton, findsNothing);
  });

  testWidgets('T7 the ambulance question: after a minute, until answered',
      (w) async {
    await event('e1', 'asystole');
    server.answer = {
      'status': 'sent',
      'ambulance': {'answer': 'no', 'by': _me}
    };
    await open(w, 'e1');
    await pass(w, 59);
    expect(question, findsNothing);
    await pass(w, 1);
    expect(question, findsOneWidget);
    await w.tap(find.text('لا'));
    await w.pump();
    await w.pump();
    expect(server.requests.single.$1, 'alert_ambulance');
    expect(server.requests.single.$2,
        {'patientId': _patient, 'eventId': 'e1', 'answer': 'no'});
    expect(question, findsNothing);
    expect(find.text('قلت إنك ما اتصلت بالإسعاف'), findsOneWidget);
  });

  testWidgets('T7 a minute from sentAt, when it is there', (w) async {
    await event('e1', 'pause',
        age: const Duration(seconds: 90),
        more: {
          'sentAt': Timestamp.fromDate(now.subtract(const Duration(seconds: 50)))
        });
    await open(w, 'e1');
    await pass(w, 9);
    expect(question, findsNothing);
    await pass(w, 1);
    expect(question, findsOneWidget);
  });

  testWidgets('T7 someone else answers: it goes, and says who', (w) async {
    await event('e1', 'asystole', age: const Duration(minutes: 2));
    await open(w, 'e1');
    expect(question, findsOneWidget);
    final doc = db.doc('users/$_patient/events/e1');
    await doc.update({'ambulance': {'answer': 'yes', 'by': 'c2'}});
    await settle(w);
    expect(question, findsNothing);
    // no name in the contract's field yet, unless they also took the alert
    expect(find.text('أحد المرافقين اتصل بالإسعاف'), findsOneWidget);
    await doc.update({'ack': {'by': 'c2', 'byName': 'فلان'}});
    await settle(w);
    expect(find.text('فلان اتصل بالإسعاف'), findsOneWidget);
  });

  testWidgets('T8 the patient is fine; a device notice: no buttons', (w) async {
    void noButtons() {
      expect(ackButton, findsNothing);
      expect(question, findsNothing);
      expect(find.byType(AmbulanceButton), findsNothing);
      expect(find.textContaining('997'), findsNothing);
    }

    const ago = Duration(hours: 2);
    await event('ok1', 'pause', age: ago, status: 'patient_ok');
    await event('ok2', 'pause',
        age: ago, status: 'closed', more: {'closeReason': 'patient_ok'});
    await event('tech', 'check_patch', age: ago, status: 'closed');
    await list(w);
    for (final id in ['ok1', 'ok2']) {
      openAlert(_patient, id);
      await settle(w);
      expect(
          find.text('القراءات مو مثالية، والمريض يقول إنه بخير. تطمن عليه.')
              .hitTestable(),
          findsOneWidget);
      noButtons();
      await w.binding.handlePopRoute();
      await settle(w);
    }
    expect(find.text('لاصقة خالد تحتاج تتأكد منها'), findsOneWidget);
    noButtons();
    openAlert(_patient, 'tech');
    await settle(w);
    noButtons();
  });

  // ------------------------------------------------------------------ V7

  final stripButton = find.text('تخطيط القلب وقت التنبيه');
  final stripComing = find.text('التخطيط لسا ما وصل، بيطلع هنا أول ما يوصل');

  testWidgets('V7 the alert has its ECG: the button opens it, read-only',
      (w) async {
    // Expected (before the first run): a VF/VT alert with stripId r1, and
    // r1's document there: the button shows, the waiting line does not. A
    // tap opens RecordingScreen for r1, read-only, with the patient's full
    // name from the link, 'خالد محمد' (not the first name).
    // Result: first run (26 Dec 2026) failed before its checks on the
    // RecordingScreen: "A RenderFlex overflowed by 34 pixels on the right"
    // in _Fact (history_screen.dart), at 360 px wide with the test font.
    // _Fact now wraps its value onto 2 lines (softWrap, maxLines 2) and the
    // card grows. Second run, still at 360 px: as expected.
    await db.doc('users/$_patient/recordings/r1').set({
      'kind': 'event',
      'eventId': 'e1',
      'startedAt': Timestamp.fromDate(now),
      'durationSec': 60,
      'storagePath': 'patients/$_patient/recordings/r1.ecg',
      'resultCode': 'VF/VT',
      'resultTier': 'emergent',
      'saved': false,
    });
    await event('e1', 'VF/VT', more: {'stripId': 'r1'});
    await open(w, 'e1');
    expect(stripButton, findsOneWidget);
    expect(stripComing, findsNothing);
    await w.ensureVisible(stripButton);
    await w.tap(stripButton);
    await settle(w);
    final screen = w.widget<RecordingScreen>(find.byType(RecordingScreen));
    expect(screen.recording.id, 'r1');
    expect(screen.readOnly, isTrue);
    expect(screen.fullName, 'خالد محمد');
  });

  testWidgets('V7 a kind that keeps its ECG, not there yet; then it comes',
      (w) async {
    // Expected (before the first run): a VF/VT alert with no stripId: the
    // waiting line shows, no button. When the server writes stripId on the
    // alert, the screen changes by itself: the button, and no line.
    // Result: as expected, first run (26 Dec 2026).
    await event('e1', 'VF/VT');
    await open(w, 'e1');
    expect(stripComing, findsOneWidget);
    expect(stripButton, findsNothing);
    await db.doc('users/$_patient/events/e1').update({'stripId': 'r1'});
    await settle(w);
    expect(stripButton, findsOneWidget);
    expect(stripComing, findsNothing);
  });

  testWidgets('V7 a kind that keeps no ECG: nothing about it', (w) async {
    // Expected (before the first run): an AF/AFL alert (not in recordOn),
    // no stripId: neither the button nor the waiting line.
    // Result: as expected, first run (26 Dec 2026).
    await event('e1', 'AF/AFL');
    await open(w, 'e1');
    expect(find.byType(AlertScreen), findsOneWidget);
    expect(stripButton, findsNothing);
    expect(stripComing, findsNothing);
  });

  testWidgets('T9 an hour and nobody took it', (w) async {
    await event('e1', 'VF/VT', age: const Duration(minutes: 59, seconds: 50));
    await list(w);
    expect(find.text('ما رد أحد على هالتنبيه'), findsNothing);
    expect(find.text('ما استلمه أحد للحين'), findsOneWidget);
    await pass(w, 15);
    expect(find.text('ما رد أحد على هالتنبيه'), findsOneWidget);
    expect(find.text(t.open), findsOneWidget); // still on top
  });

  testWidgets('the list: every patient, the open ones first', (w) async {
    await event('closed', 'WCT', status: 'closed');
    await event('asking', 'AF/AFL', status: 'asking_patient');
    await event('open', 'pause',
        patientId: 'patient2', age: const Duration(minutes: 5));
    await event('taken', 'fast_narrow',
        age: const Duration(hours: 3),
        status: 'acknowledged',
        more: {'ack': {'by': _me, 'byName': 'أنا'}});
    await list(w);
    double y(String kind) => w.getTopLeft(find.textContaining(kind)).dy;
    expect(y('نورة: توقف قصير'), lessThan(y(t.earlier)));
    expect(y('خالد: نبض سريع وخطير'), greaterThan(y(t.earlier)));
    expect(y('خالد: نبض سريع مفاجئ'), greaterThan(y(t.earlier)));
    expect(find.textContaining('غير منتظم'), findsNothing); // still asked
    await pass(w, 65);
    expect(find.textContaining('غير منتظم'), findsOneWidget);
  });

  testWidgets('one patient does not load: said, and tried again', (w) async {
    var tries = 0;
    await show(
        w,
        CaregiverAlertsScreen(
          isArabic: true,
          uid: _me,
          links: () => ++tries == 1
              ? Stream.error(StateError('offline'))
              : Stream.value([link(_patient, 'خالد')]),
          events: _FailsOnce(),
        ));
    await w.pump();
    await w.pump();
    expect(find.text(t.loadFailed), findsOneWidget);
    await pass(w, 5);
    expect(find.text(t.loadFailedFor('خالد')), findsOneWidget);
    await pass(w, 5);
    expect(find.text(t.loadFailedFor('خالد')), findsNothing);
    expect(find.text(t.none), findsOneWidget);
  });

  testWidgets('openAlert before the app is up; an alert that is not there',
      (w) async {
    openAlert(_patient, 'e1');
    await list(w);
    expect(find.byType(AlertScreen), findsOneWidget);
    expect(find.text(t.gone), findsOneWidget);
    expect(alertToOpen.value, isNull);
  });

  // -------------------------------------------------------------- others

  testWidgets('T10 the demo is off here', (w) async {
    expect(alertDemo, isFalse);
    expect(PatientAlertFeed.instance, same(feed));
  });

  testWidgets('the demo: every page of it opens', (w) async {
    w.view.physicalSize = const Size(360, 900);
    w.view.devicePixelRatio = 1;
    addTearDown(w.view.reset);
    await w.pumpWidget(const AlertDemoApp());
    await w.tap(find.text('تنبيه طارئ من الذكاء'));
    await settle(w);
    expectAlerted();
    await w.pump(const Duration(seconds: 7));
    await w.pump();
    expect(find.text('سارة استلم التنبيه'), findsOneWidget);
    await w.tap(find.text(sos.close));
    await settle(w);
    await w.tap(find.text('سؤال الأعراض'));
    await settle(w);
    await w.tap(find.text('أنا بخير'));
    await settle(w);
    await settle(w);
    await w.tap(find.text(t.done));
    await settle(w);
    await w.tap(find.text('فتح تنبيه من إشعار'));
    await settle(w);
    await settle(w);
    await w.tap(ackButton);
    await settle(w);
    await settle(w);
    expect(find.textContaining('استلمته أنت'), findsOneWidget);
    expect(w.takeException(), isNull);
  });

  testWidgets('Do Not Disturb: once per account', (w) async {
    SharedPreferencesAsyncPlatform.instance =
        InMemorySharedPreferencesAsync.empty();
    Future<void> signIn(String uid) async {
      await show(
          w,
          DndFirstTime(
              key: UniqueKey(),
              uid: uid,
              isArabic: true,
              child: const Scaffold()));
      await settle(w);
    }

    await signIn('u1');
    expect(find.text('لا تشغل وضع عدم الإزعاج، عشان توصلك تنبيهات منجي.'),
        findsOneWidget);
    await w.tap(find.text(t.gotIt));
    await settle(w);
    expect(find.byType(DndCard), findsNothing);
    expect(await SharedPreferencesAsync().getBool('dnd_card_seen_u1'), isTrue);
    await signIn('u1');
    expect(find.byType(DndCard), findsNothing);
    await signIn('u2');
    expect(find.byType(DndCard), findsOneWidget);
  });

  for (final ar in [true, false]) {
    testWidgets('large text on a small phone fits (${ar ? 'ar' : 'en'})',
        (w) async {
      const size = Size(320, 568);
      Future<void> check() async {
        expect(w.takeException(), isNull);
        await expectLater(w, meetsGuideline(androidTapTargetGuideline));
        await expectLater(w, meetsGuideline(textContrastGuideline));
      }

      await patient(w, ar: ar, scale: 1.6, size: size);
      await raise(w, alert('pause'));
      await check();
      await pass(w, 31);
      await check();

      await event('e1', 'asystole', age: const Duration(minutes: 5));
      await event('e2', 'monitoring_stopped', status: 'closed');
      await w.pumpWidget(const SizedBox());
      await list(w, ar: ar, scale: 1.6, size: size);
      await check();
      openAlert(_patient, 'e1');
      await settle(w);
      await check();
    });
  }
}

class _FailsOnce implements AlertEvents {
  int _tries = 0;
  @override
  Stream<List<AlertEvent>> latest(String patientId) => _tries++ == 0
      ? Stream.error(StateError('offline'))
      : Stream.value(const []);
  @override
  Stream<AlertEvent?> one(String patientId, String eventId) =>
      Stream.value(null);
}
