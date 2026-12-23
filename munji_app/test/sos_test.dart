import 'dart:async';

import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/l10n/sos_strings.dart';
import 'package:munji_app/screens/patient_shell.dart';
import 'package:munji_app/screens/sos_screen.dart';
import 'package:munji_app/services/sos_call.dart';
import 'package:munji_app/services/sos_service.dart';
import 'package:munji_app/theme/munji_theme.dart';
import 'package:munji_app/widgets/sos_bar.dart';
import 'package:munji_app/widgets/vitals.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';

const _patient = 'patient1';

class _Phone implements SosStore {
  final log = <String>[];
  final saved = <SosAlert>[];
  final requests = <Map<String, Object>>[];
  final dialled = <Uri>[];
  int failures = 0; // sends that fail before one succeeds
  bool callOpens = true;
  Completer<void>? saveGate, sendGate;

  @override
  Future<List<SosAlert>> load() async => [...saved];
  @override
  Future<void> add(SosAlert a) async {
    log.add('save');
    await saveGate?.future;
    saved.add(a);
    log.add('saved');
  }

  @override
  Future<void> remove(String id) async =>
      saved.removeWhere((a) => a.eventId == id);

  Future<void> send(Map<String, Object> r) async {
    log.add('send');
    requests.add(r);
    await sendGate?.future;
    if (failures > 0) {
      failures--;
      throw StateError('no server');
    }
  }

  Future<bool> call() => callAmbulance(launch: (u) async {
        log.add('call');
        dialled.add(u);
        return callOpens;
      });

  List<Object?> get ids => [for (final r in requests) r['eventId']];
}

void main() {
  const t = SosStrings(true);
  late _Phone phone;
  late FakeFirebaseFirestore db;
  late PhoneSosAlerts alerts;
  late Duration later; // how far the phone's clock is ahead of the real one

  PhoneSosAlerts newRun() => SosAlerts.instance = PhoneSosAlerts(
      store: phone,
      send: phone.send,
      now: () => DateTime.now().add(later));

  setUp(() {
    phone = _Phone();
    later = Duration.zero;
    db = FakeFirebaseFirestore();
  });

  Future<void> link(List<String> ids) => db.doc('users/$_patient').set({
        'patient': {'caregiverIds': ids}
      });

  Widget app(Widget home, {bool ar = true, double scale = 1}) {
    final locale = Locale(ar ? 'ar' : 'en');
    return MaterialApp(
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
    );
  }

  void size(WidgetTester w, Size s) {
    w.view.physicalSize = s;
    w.view.devicePixelRatio = 1;
    addTearDown(w.view.reset);
  }

  /// A page with a button that opens the countdown, as the real one does.
  Future<void> press(WidgetTester w,
      {bool ar = true, double scale = 1}) async {
    size(w, const Size(360, 740));
    alerts = newRun()..start(_patient);
    addTearDown(() => alerts.stop());
    await w.pumpWidget(app(
      Builder(
        builder: (context) => Scaffold(
          body: TextButton(
            child: const Text('SOS'),
            onPressed: () => Navigator.of(context).push(MaterialPageRoute<void>(
              builder: (_) => SosScreen(
                  isArabic: ar, call: phone.call, watch: SosWatch(db: db)),
            )),
          ),
        ),
      ),
      ar: ar,
      scale: scale,
    ));
    await w.tap(find.text('SOS'));
    await w.pump();
    await w.pump(const Duration(milliseconds: 400)); // the page slides in
  }

  Future<void> countDown(WidgetTester w) async {
    for (var i = 0; i < 5; i++) {
      await w.pump(const Duration(seconds: 1));
    }
    await w.pump();
    await w.pump();
  }

  void expectNothing() {
    expect(phone.log, isEmpty);
    expect(phone.saved, isEmpty);
    expect(alerts.unsent.value, isNull);
  }

  testWidgets('S1 cancel before the end: nothing saved, sent or called',
      (w) async {
    var buzz = 0;
    w.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform, (m) async {
      if (m.method == 'HapticFeedback.vibrate') buzz++;
      return null;
    });
    addTearDown(() => w.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null));
    await press(w);
    expect(find.text('5'), findsOneWidget);
    for (final n in ['4', '3', '2', '1']) {
      await w.pump(const Duration(seconds: 1));
      expect(find.text(n), findsOneWidget);
    }
    expect(buzz, 5);
    await w.tap(find.text(t.cancel));
    await w.pump(const Duration(seconds: 10));
    await w.pumpAndSettle();
    expect(find.text('SOS'), findsOneWidget); // back where they were
    expectNothing();
  });

  testWidgets('S1 going back in the last moment is a cancel too', (w) async {
    await press(w);
    await w.pump(const Duration(milliseconds: 4550)); // 4.95 s of 5
    await w.binding.handlePopRoute();
    for (var i = 0; i < 10; i++) {
      await w.pump(const Duration(milliseconds: 100));
    }
    await w.pumpAndSettle();
    expect(find.text('SOS'), findsOneWidget);
    expectNothing();
  });

  testWidgets('S2 the count ends: one alert, sent once, 997 opens', (w) async {
    await link(['c1']);
    phone.sendGate = Completer();
    await press(w);
    final before = DateTime.now().millisecondsSinceEpoch;
    await countDown(w);

    expect(phone.saved, hasLength(1));
    expect(find.text(t.sending), findsOneWidget);
    expect([for (final u in phone.dialled) '$u'], ['tel:997']);
    final r = phone.requests.single;
    expect(r, {
      'eventId': phone.saved.single.eventId,
      'kind': 'sos',
      'tier': 'emergent',
      'caregiver': 'now',
      'source': 'sos',
      'detectedAt': isA<int>(),
    });
    expect(r['eventId'], matches(RegExp(r'^[0-9a-f]{32}$')));
    expect(r['detectedAt'] as int, closeTo(before, 60000));

    phone.sendGate!.complete();
    await w.pump();
    await w.pump();
    expect(find.text(t.sent), findsOneWidget);
    expect(phone.saved, isEmpty);
    await w.pump(const Duration(minutes: 5));
    expect(phone.requests, hasLength(1));
    expect(phone.dialled, hasLength(1));
    for (final line in t.guidance) {
      expect(find.text(line), findsOneWidget);
    }
  });

  testWidgets('S3 saved, then sent, and the call does not wait for the server',
      (w) async {
    phone.saveGate = Completer();
    phone.sendGate = Completer(); // the server never answers
    await press(w);
    await countDown(w);
    expect(phone.log, ['save']);
    phone.saveGate!.complete();
    await w.pump();
    await w.pump();
    expect(phone.log, ['save', 'saved', 'send', 'call']);
    phone.sendGate!.complete();
    await w.pump();
  });

  testWidgets('S3 a phone that cannot save still sends and calls', (w) async {
    phone.saveGate = Completer();
    await press(w);
    await countDown(w);
    await w.pump(const Duration(seconds: 1));
    await w.pump();
    expect(phone.log, ['save', 'send', 'call']);
  });

  testWidgets('S4 two failures, then through: 3 attempts, one id', (w) async {
    await link(['c1']);
    phone.failures = 2;
    await press(w);
    await countDown(w);
    expect(find.text(t.failed), findsOneWidget);
    expect(phone.saved, hasLength(1));
    await w.pump(const Duration(seconds: 5));
    await w.pump();
    expect(phone.requests, hasLength(2));
    await w.pump(const Duration(seconds: 10));
    await w.pump();
    expect(find.text(t.sent), findsOneWidget);
    expect(phone.requests, hasLength(3));
    expect(phone.ids.toSet(), hasLength(1));
    expect(phone.log.where((l) => l == 'save'), hasLength(1));
    expect(phone.dialled, hasLength(1));
    expect(phone.saved, isEmpty);
  });

  testWidgets('S4 back in the app: tries again at once', (w) async {
    phone.failures = 1;
    await press(w);
    await countDown(w);
    expect(phone.requests, hasLength(1));
    for (final s in [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      w.binding.handleAppLifecycleStateChanged(s);
    }
    await w.pump();
    expect(phone.requests, hasLength(2));
    expect(phone.ids.toSet(), hasLength(1));
  });

  testWidgets('S5 closed before it was sent: the next opening sends the same id',
      (w) async {
    phone.failures = 1;
    await press(w);
    await countDown(w);
    final id = phone.saved.single.eventId;
    alerts.stop(); // the app is gone

    alerts = newRun()..start('someone else');
    await w.pump();
    expect(phone.requests, hasLength(1)); // not theirs to send
    alerts.stop();

    alerts = newRun()..start(_patient);
    await w.pump();
    await w.pump();
    expect(phone.ids, [id, id]);
    expect(phone.saved, isEmpty);
    expect(alerts.unsent.value, isNull);
  });

  test('S5 what is saved on the phone reads back the same', () async {
    SharedPreferencesAsyncPlatform.instance =
        InMemorySharedPreferencesAsync.empty();
    final a = SosAlert.create(_patient), b = SosAlert.create(_patient);
    final store = PrefsSosStore();
    await Future.wait([store.add(a), store.add(b)]);
    expect([for (final x in await PrefsSosStore().load()) x.toRequest()],
        [a.toRequest(), b.toRequest()]);
    await store.remove(a.eventId);
    expect((await store.load()).single.eventId, b.eventId);

    await SharedPreferencesAsync().setString('sos_unsent', '{broken');
    await store.add(a); // still saves
    expect((await store.load()).single.eventId, a.eventId);
  });

  testWidgets('S6 a caregiver takes it: their name shows', (w) async {
    await link(['c1']);
    await press(w);
    await countDown(w);
    expect(find.text(t.sent), findsOneWidget);
    final id = phone.requests.single['eventId'];
    await db.doc('users/$_patient/events/$id').set({'kind': 'sos', 'ack': null});
    await w.pump();
    expect(find.text(t.sent), findsOneWidget);
    await db.doc('users/$_patient/events/$id').update({
      'ack': {'by': 'c1', 'byName': 'فلان', 'at': DateTime(2026)}
    });
    await w.pump();
    await w.pump();
    expect(find.text('فلان استلم التنبيه'), findsOneWidget);
  });

  testWidgets('S7 no caregiver: 997 still opens, and the screen says so',
      (w) async {
    await link([]);
    await press(w);
    await countDown(w);
    expect(phone.dialled, hasLength(1));
    expect(phone.requests, hasLength(1));
    expect(find.text('ما عندك مرافق مربوط'), findsOneWidget);
    await w.tap(find.text('اتصل بالإسعاف 997'));
    await w.pump();
    expect(phone.dialled, hasLength(2));
  });

  testWidgets('the call screen does not open: the number is shown', (w) async {
    phone.callOpens = false;
    await press(w);
    await countDown(w);
    expect(find.text(t.callFailed), findsOneWidget);
  });

  testWidgets('the button: one press, one countdown; a line while unsent',
      (w) async {
    size(w, const Size(360, 740));
    phone.saved.add(SosAlert.create(_patient));
    phone.sendGate = Completer();
    alerts = newRun()..start(_patient);
    addTearDown(() => alerts.stop());
    await w.pumpWidget(app(const Scaffold(bottomNavigationBar: SosBar(isArabic: true))));
    await w.pump();
    expect(find.text(t.unsent), findsOneWidget);
    phone.sendGate!.complete();
    await w.pump();
    await w.pump();
    expect(find.text(t.unsent), findsNothing);

    final button = find.byType(ElevatedButton);
    expect(w.getSize(button).height, greaterThanOrEqualTo(56));
    await w.tap(button);
    await w.tap(button, warnIfMissed: false);
    await w.pump();
    await w.pump(const Duration(milliseconds: 400));
    expect(find.byType(SosScreen), findsOneWidget);
    await w.tap(find.text(t.cancel));
    await w.pumpAndSettle();
    expect(find.byType(SosScreen), findsNothing);
    expect(phone.dialled, isEmpty);
    await w.tap(button);
    await w.pump();
    await w.pump(const Duration(milliseconds: 400));
    expect(find.byType(SosScreen), findsOneWidget); // and it works again
    await w.tap(find.text(t.cancel));
    await w.pumpAndSettle();
  });

  testWidgets('older than an hour: never sent, and the patient is told',
      (w) async {
    size(w, const Size(360, 740));
    final old = SosAlert(
        eventId: 'old',
        patientId: _patient,
        detectedAt: DateTime.now().subtract(const Duration(minutes: 61)));
    phone.saved.add(old);
    alerts = newRun()..start(_patient);
    addTearDown(() => alerts.stop());
    await w.pumpWidget(
        app(const Scaffold(bottomNavigationBar: SosBar(isArabic: true))));
    await w.pump();
    final text = t.expired(old.detectedAt);
    expect(find.text(text), findsOneWidget);
    expect(find.text(t.unsent), findsNothing);

    alerts.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await w.pump(const Duration(hours: 3));
    expect(phone.requests, isEmpty);
    expect(phone.saved, hasLength(1)); // told again until it is opened

    await alerts.dismiss('other');
    // Opened, and closed: it is not repeated. (SosWatch needs Firebase, so
    // the page itself is in the next test.)
    await alerts.dismiss('old');
    await w.pump();
    expect(find.text(text), findsNothing);
    expect(phone.saved, isEmpty);
    expect(phone.requests, isEmpty);
  });

  testWidgets('the hour ends while trying: it stops, says so, and is forgotten',
      (w) async {
    await link(['c1']);
    phone.failures = 1000;
    await press(w);
    await countDown(w);
    later = const Duration(minutes: 59, seconds: 40);
    await w.pump(const Duration(seconds: 5));
    await w.pump();
    expect(phone.requests, hasLength(2)); // still inside the hour
    expect(find.text(t.failed), findsOneWidget);

    later = const Duration(hours: 1);
    await w.pump(const Duration(seconds: 10));
    await w.pump();
    final at = phone.saved.single.detectedAt;
    expect(find.text(t.expired(at)), findsOneWidget);
    await w.pump(const Duration(hours: 3));
    expect(phone.requests, hasLength(2));
    expect(find.text('اتصل بالإسعاف 997'), findsOneWidget);

    await w.tap(find.text(t.close));
    await w.pumpAndSettle();
    expect(phone.saved, isEmpty);
    expect(alerts.unsent.value, isNull);
  });

  test('the limit is one hour', () {
    expect(sosAlertLifetime, const Duration(hours: 1));
  });

  test('the expired text: today, yesterday, or the full date', () {
    String text(DateTime at, DateTime now, {bool ar = true}) =>
        SosStrings(ar).expired(at, now: now);
    final at = DateTime(2026, 12, 31, 15, 5);
    expect(text(at, DateTime(2026, 12, 31, 23, 59)),
        'تنبيه الطوارئ الساعة 3:05 م ما وصل لمرافقيك');
    // yesterday by the calendar, also into a new year
    expect(text(at, DateTime(2027, 1, 1, 0, 1)),
        'تنبيه الطوارئ أمس الساعة 3:05 م ما وصل لمرافقيك');
    expect(text(at, DateTime(2027, 1, 1, 23, 59)), contains('أمس'));
    expect(text(at, DateTime(2027, 1, 2)),
        'تنبيه الطوارئ يوم 31 ديسمبر 2026 الساعة 3:05 م ما وصل لمرافقيك');
    expect(text(DateTime(2026, 1, 1, 0, 30), DateTime(2026, 1, 1, 2)),
        contains('12:30 ص'));
    expect(text(at, DateTime(2027, 1, 1), ar: false),
        'Your emergency alert yesterday at 3:05 PM did not reach your caregivers');
    expect(text(at, DateTime(2027, 1, 2), ar: false),
        contains('on 31 Dec 2026 at 3:05 PM'));
  });

  testWidgets('on Home only: the button and the line above it', (w) async {
    size(w, const Size(320, 568));
    phone.saved.add(SosAlert.create(_patient));
    phone.failures = 1000;
    alerts = newRun()..start(_patient);
    var index = 0;
    await w.pumpWidget(app(StatefulBuilder(
      builder: (context, setState) => Scaffold(
        bottomNavigationBar: PatientBottomBar(
          isArabic: true,
          index: index,
          onTap: (i) => setState(() => index = i),
          items: [
            for (var i = 0; i < 5; i++) MunjiNavItem(Icons.circle, 'tab$i'),
          ],
        ),
      ),
    )));
    await w.pump();
    expect(find.byType(SosBar), findsOneWidget);
    expect(find.text(t.unsent), findsOneWidget);
    for (var i = 1; i < 5; i++) {
      await w.tap(find.text('tab$i'));
      await w.pump(const Duration(milliseconds: 300));
      expect(find.byType(SosBar), findsNothing, reason: 'tab$i');
      expect(find.text(t.unsent), findsNothing, reason: 'tab$i');
    }
    await w.tap(find.text('tab0'));
    await w.pump(const Duration(milliseconds: 300));
    expect(find.byType(SosBar), findsOneWidget);
    expect(find.text(t.unsent), findsOneWidget);
    expect(w.takeException(), isNull);
    alerts.stop(); // its retry timer
  });

  for (final ar in [true, false]) {
    testWidgets('large text fits (${ar ? 'ar' : 'en'})', (w) async {
      phone.failures = 1;
      await press(w, ar: ar, scale: 1.6);
      await expectLater(w, meetsGuideline(androidTapTargetGuideline));
      await expectLater(w, meetsGuideline(textContrastGuideline));
      await countDown(w);
      await expectLater(w, meetsGuideline(androidTapTargetGuideline));
      expect(w.takeException(), isNull);
      alerts.stop(); // its retry timer
    });
  }
}
