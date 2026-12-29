// "أخذته" / "Taken" and the doses of the day (dec27, part 3).
//
// Above each test: what it should do, written before the first run. Below
// the expectation: what the run gave.

import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart'
    show AndroidFlutterLocalNotificationsPlugin;
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/screens/meds_opener.dart';
import 'package:munji_app/screens/meds_screen.dart';
import 'package:munji_app/services/alert_push.dart';
import 'package:munji_app/services/alert_service.dart' show AlertRef;
import 'package:munji_app/services/link_service.dart';
import 'package:munji_app/services/local_notifications.dart';
import 'package:munji_app/services/med_alarms.dart';
import 'package:munji_app/services/med_doses.dart';
import 'package:munji_app/services/med_reminders.dart';
import 'package:munji_app/services/med_schedule.dart';
import 'package:munji_app/theme/munji_theme.dart';
import 'package:munji_app/widgets/sos_bar.dart';
import 'package:timezone/timezone.dart' as tz;

const _p = 'p1';
const _key = 'aspirin100mg';
const _caregiver = 'c1';

class _Messages implements AlertMessages {
  final opened = StreamController<RemoteMessage>.broadcast();
  final foreground = StreamController<RemoteMessage>.broadcast();
  @override
  Future<RemoteMessage?> getInitialMessage() async => null;
  @override
  Stream<RemoteMessage> get onMessageOpenedApp => opened.stream;
  @override
  Stream<RemoteMessage> get onMessage => foreground.stream;
  @override
  Future<void> requestPermission() async {}
}

class _Shower implements AlertPushShower {
  @override
  Future<void> prepare({required bool isArabic}) async {}
  @override
  Future<void> show(AlertRef ref,
      {required String title,
      required String body,
      required bool high,
      required bool isArabic}) async {}
  @override
  Future<String?> launchPayload() async => null;
}

void main() {
  late FakeFirebaseFirestore db;
  late tz.Location riyadh;
  late DateTime now;

  setUp(() async {
    db = FakeFirebaseFirestore();
    riyadh = zoneNamed('Asia/Riyadh');
    // Saturday 26 Dec 2026, 08:40 in Riyadh
    now = DateTime.utc(2026, 12, 26, 5, 40);
    medsToOpen.value = null;
  });

  Future<void> medicine(String key, String name, String time,
      {List<int> days = MedAlarm.allDays}) =>
      db.doc('medAlarms/${_p}_$key').set({
        'patientId': _p,
        'medKey': key,
        'medName': name,
        'dose': '',
        'timeLocal': time,
        'repeatDays': days,
        'enabled': true,
        'createdBy': _p,
        'updatedAt': Timestamp.fromDate(DateTime.utc(2026, 11, 1)),
      });

  Future<Map<String, dynamic>?> dose(String id) async =>
      (await db.doc('medDoses/$id').get()).data();

  Future<int> doses() async => (await db.collection('medDoses').get()).size;

  Future<void> settle(WidgetTester w) async {
    for (var i = 0; i < 8; i++) {
      await w.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> app(WidgetTester w, Widget home, {bool ar = true}) async {
    w.view.physicalSize = const Size(400, 1600);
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
      home: home,
    ));
    await settle(w);
  }

  MedsOpener opener() => MedsOpener(
        patientId: _p,
        isArabic: true,
        alarms: MedAlarmRepository(db: db),
        doses: MedDoseRepository(db: db),
        zone: riyadh,
        now: () => now,
        launch: () async => null,
        child: const Scaffold(body: Text('home')),
      );

  // ------------------------------------------------------------------ M11

  // M11, from the notification: "أخذته" on the 08:00 reminder, pressed at
  // 08:40, writes medDoses/p1_aspirin100mg_20261226_0800 (the patient's
  // clock) with takenBy p1, takenByRole patient, scheduledAt 05:00 UTC and
  // expireAt 90 days later; the medicines open and say "انسجلت". Pressed
  // again: still one document, takenAt unchanged. Another patient's
  // reminder does nothing.
  // Result: failed on the first run, at the scheduledAt check: the test
  // compared toDate() (local time) with a UTC DateTime, and DateTime ==
  // asks for the same kind of zone; the moment was right (05:00 UTC). The
  // comparison was put in UTC, the expected moment unchanged; passed on the
  // second run (27 Dec 2026).
  testWidgets('M11 "أخذته" on the reminder records the dose once', (w) async {
    await medicine(_key, 'Aspirin 100 mg', '08:00');
    await app(w, opener());
    final payload = medPayload(patientId: _p, medKey: _key, hour: 8, minute: 0);

    await LocalNotifications.onMedPressed!(
        medPayload(patientId: 'someone else', medKey: _key, hour: 8, minute: 0),
        medTakenAction);
    await settle(w);
    expect(await doses(), 0);
    expect(find.byType(MedsScreen), findsNothing);

    await LocalNotifications.onMedPressed!(payload, medTakenAction);
    await settle(w);
    final id = '${_p}_${_key}_20261226_0800';
    final d = (await dose(id))!;
    expect(d['patientId'], _p);
    expect(d['medKey'], _key);
    expect(d['takenBy'], _p);
    expect(d['takenByRole'], 'patient');
    // the same moment: toDate() is local time, and DateTime == also asks
    // for the same kind of zone, so both are compared in UTC
    expect((d['scheduledAt'] as Timestamp).toDate().toUtc(), DateTime.utc(2026, 12, 26, 5));
    expect((d['expireAt'] as Timestamp).toDate().toUtc(),
        DateTime.utc(2026, 12, 26, 5).add(const Duration(days: 90)));
    expect(d['takenAt'], isA<Timestamp>());
    expect(find.byType(MedsScreen), findsOneWidget);
    expect(find.text('انسجلت'), findsOneWidget);

    await LocalNotifications.onMedPressed!(payload, medTakenAction);
    await settle(w);
    expect(await doses(), 1);
    expect((await dose(id))!['takenAt'], d['takenAt']);
    expect(find.byType(MedsScreen), findsOneWidget); // not a second page
  });

  // Pressing the reminder itself: the medicines open, nothing is written.
  // Result: passed on the first run (27 Dec 2026).
  testWidgets('M11 pressing the reminder opens the medicines only', (w) async {
    await medicine(_key, 'Aspirin 100 mg', '08:00');
    await app(w, opener());
    await LocalNotifications.onMedPressed!(
        medPayload(patientId: _p, medKey: _key, hour: 8, minute: 0), null);
    await settle(w);
    expect(find.byType(MedsScreen), findsOneWidget);
    expect(find.byType(BackButtonIcon), findsOneWidget);
    expect(await doses(), 0);
  });

  // On the patient's phone the medicines open with openScreen: with the SOS
  // bar under them (the home here has none), and two quick presses open one
  // page. (After the move to b04fb00, 29 Dec 2026.)
  // Result: passed on the first run (29 Dec 2026).
  testWidgets('M11 the medicines open with the SOS bar, once', (w) async {
    await medicine(_key, 'Aspirin 100 mg', '08:00');
    await app(w, opener());
    expect(find.byType(SosBar), findsNothing);
    final payload = medPayload(patientId: _p, medKey: _key, hour: 8, minute: 0);
    unawaited(LocalNotifications.onMedPressed!(payload, null));
    unawaited(LocalNotifications.onMedPressed!(payload, null));
    await settle(w);
    expect(find.byType(MedsScreen), findsOneWidget);
    expect(find.byType(SosBar), findsOneWidget);
    expect(await doses(), 0);
  });

  // The reminder that started the app ("أخذته" pressed while it was
  // closed) is handled as well.
  // Result: passed on the first run (27 Dec 2026).
  testWidgets('M11 "أخذته" that started the app', (w) async {
    await medicine(_key, 'Aspirin 100 mg', '08:00');
    await app(
        w,
        MedsOpener(
          patientId: _p,
          isArabic: true,
          alarms: MedAlarmRepository(db: db),
          doses: MedDoseRepository(db: db),
          zone: riyadh,
          now: () => now,
          launch: () async =>
              (medPayload(patientId: _p, medKey: _key, hour: 8, minute: 0), medTakenAction),
          child: const Scaffold(body: Text('home')),
        ));
    expect(await doses(), 1);
    expect(find.text('انسجلت'), findsOneWidget);
  });

  // M11, from the medicines screen: a caregiver presses "أخذته" on the
  // missed 08:00 dose → the same id, takenBy c1, takenByRole caregiver,
  // written once; the button goes and the row says "انأخذت ...".
  // Result: passed on the first run (27 Dec 2026).
  testWidgets('M11 "أخذته" on the medicines screen records the dose once', (w) async {
    await medicine(_key, 'Aspirin 100 mg', '08:00');
    await app(
        w,
        MedsScreen(
          isArabic: true,
          patientId: _p,
          fullName: 'Delta Four',
          uid: _caregiver,
          repository: MedAlarmRepository(db: db),
          doses: MedDoseRepository(db: db),
          zone: riyadh,
          now: () => now,
        ));
    expect(find.text('فاتت'), findsOneWidget);
    await w.tap(find.text('أخذته'));
    await settle(w);
    final d = (await dose('${_p}_${_key}_20261226_0800'))!;
    expect(d['takenBy'], _caregiver);
    expect(d['takenByRole'], 'caregiver');
    expect(await doses(), 1);
    expect(find.text('أخذته'), findsNothing);
    expect(find.textContaining('انأخذت '), findsOneWidget);
    expect(find.text('انسجلت'), findsOneWidget);
  });

  // ------------------------------------------------------------------ M12

  // M12: three doses today, at 07:00 (taken at 07:05), 08:00 (not taken,
  // missed at 08:40) and 10:00 (upcoming) → "انأخذت 7:05 ص", "فاتت",
  // "قادمة", in order of time, and "أخذته" only on the missed one. A
  // medicine not on today's day is not listed.
  // Result: passed on the first run (27 Dec 2026).
  testWidgets('M12 today: taken, missed, upcoming', (w) async {
    await medicine('omega3', 'Omega 3', '07:00');
    await medicine(_key, 'Aspirin 100 mg', '08:00');
    await medicine('vitamind', 'Vitamin D', '10:00');
    await medicine('weekly', 'Weekly pill', '09:00', days: [1]); // Mondays
    await db.doc('medDoses/${_p}_omega3_20261226_0700').set({
      'patientId': _p,
      'medKey': 'omega3',
      'scheduledAt': Timestamp.fromDate(DateTime.utc(2026, 12, 26, 4)),
      'expireAt': Timestamp.fromDate(DateTime.utc(2026, 12, 26, 4).add(doseKeep)),
      'takenAt': Timestamp.fromDate(DateTime.utc(2026, 12, 26, 4, 5)),
      'takenBy': _p,
      'takenByRole': 'patient',
    });
    await app(
        w,
        MedsScreen(
          isArabic: true,
          uid: _p,
          repository: MedAlarmRepository(db: db),
          doses: MedDoseRepository(db: db),
          zone: riyadh,
          now: () => now,
        ));
    expect(find.text('اليوم'), findsOneWidget);
    final taken = find.text('انأخذت 7:05 ص');
    final missed = find.text('فاتت');
    final upcoming = find.text('قادمة');
    for (final f in [taken, missed, upcoming]) {
      expect(f, findsOneWidget);
    }
    expect(w.getCenter(taken).dy, lessThan(w.getCenter(missed).dy));
    expect(w.getCenter(missed).dy, lessThan(w.getCenter(upcoming).dy));
    expect(find.text('أخذته'), findsOneWidget);
    expect(find.textContaining('Weekly pill ·'), findsNothing);
    expect(find.textContaining('· Weekly pill'), findsNothing);
  });

  // The rules of the day, directly: due within 30 minutes ("حان موعدها",
  // with "أخذته"), missed from 30; a dose before the medicine's last change
  // does not count unless it was taken; a switched-off one is not listed.
  // Result: passed on the first run (27 Dec 2026).
  test('today: due, missed, and the last change', () {
    MedAlarm a(String key, String time, {DateTime? changed, bool on = true}) =>
        MedAlarm(
            id: '${_p}_$key',
            patientId: _p,
            medKey: key,
            medName: key,
            dose: '',
            timeLocal: time,
            repeatDays: MedAlarm.allDays,
            enabled: on,
            updatedAt: changed);
    final at = tz.TZDateTime.from(now, riyadh); // 08:40
    final list = todayDoses([
      a('due', '08:20'),
      a('missed', '08:10'),
      a('late', '08:00', changed: DateTime.utc(2026, 12, 26, 5, 20)), // 08:20
      a('off', '08:00', on: false),
    ], const {}, at);
    expect([for (final d in list) (d.alarm.medKey, d.state, d.canTake)], [
      ('missed', DoseState.missed, true),
      ('due', DoseState.due, true),
    ]);
    final taken = todayDoses([a('late', '08:00', changed: DateTime.utc(2026, 12, 26, 5, 20))],
        {'${_p}_late_20261226_0800': DateTime.utc(2026, 12, 26, 5, 10)}, at);
    expect(taken.single.state, DoseState.taken);
    expect(taken.single.canTake, isFalse);
  });

  // The id is on the patient's clock: 08:00 in Dubai is 04:00 UTC, the same
  // id as the server's; a reminder pressed after midnight is yesterday's.
  // Result: passed on the first run (27 Dec 2026).
  test('the dose id and the reminder\'s day', () {
    final dubai = zoneNamed('Asia/Dubai');
    final at = tz.TZDateTime(dubai, 2026, 12, 26, 8);
    expect(at.toUtc(), DateTime.utc(2026, 12, 26, 4));
    expect(doseIdOf(_p, _key, at), '${_p}_${_key}_20261226_0800');
    final afterMidnight = tz.TZDateTime(riyadh, 2026, 12, 27, 0, 10);
    expect(doseIdOf(_p, _key, lastAt(afterMidnight, 23, 30)), '${_p}_${_key}_20261226_2330');
    expect(doseIdOf(_p, _key, lastAt(afterMidnight, 0, 5)), '${_p}_${_key}_20261227_0005');
    expect(zoneNamed('GMT+03:00').name, 'Asia/Riyadh');
    expect(zoneNamed(null).name, 'Asia/Riyadh');
    expect(medPayloadOf(medPayload(patientId: _p, medKey: _key, hour: 8, minute: 5)),
        (patientId: _p, medKey: _key, hour: 8, minute: 5));
    expect(medPayloadOf('{"type":"alert"}'), isNull);
    expect(medPayloadOf('not json'), isNull);
  });

  // The reminder on Android carries the payload and the "أخذته" action,
  // which opens the app (showsUserInterface); in English "Taken".
  // Result: passed on the first run (27 Dec 2026).
  testWidgets('the reminder has its payload and "أخذته"', (w) async {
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
      tz.setLocalLocation(riyadh);
      for (final ar in [true, false]) {
        await PluginMedNotifier().schedule(
            const MedReminder(
                id: 1 << 30,
                medName: 'Aspirin',
                dose: '',
                weekday: null,
                hour: 8,
                minute: 0,
                patientId: _p,
                medKey: _key),
            isArabic: ar,
            exact: true);
        final args = calls.lastWhere((c) => c.method == 'zonedSchedule').arguments as Map;
        expect(medPayloadOf(args['payload'] as String),
            (patientId: _p, medKey: _key, hour: 8, minute: 0));
        final action = ((args['platformSpecifics'] as Map)['actions'] as List).single as Map;
        expect(action['id'], 'med_taken');
        expect(action['title'], ar ? 'أخذته' : 'Taken');
        expect(action['showsUserInterface'], isTrue);
      }
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  // ----------------------------------------------------------------- M13b

  // M13b: the caregiver is on another tab; a munji_med push pressed (in the
  // background) opens that patient's medicines, with their name, through
  // AlertPush and medsToOpen. A patient who is not linked opens nothing.
  // Result: passed on the first run (27 Dec 2026).
  // Added 29 Dec 2026, after the move to openScreen: no SOS bar on the
  // caregiver's side.
  // Result: passed on the first run (29 Dec 2026).
  testWidgets('M13b a missed-dose push opens the right patient\'s medicines',
      (w) async {
    await medicine(_key, 'Aspirin 100 mg', '08:00');
    final links = [
      CareLink(
          patientId: 'p0',
          caregiverId: _caregiver,
          patientName: 'Other Person',
          caregiverName: '',
          relation: null,
          priority: 1,
          activatedAt: null),
      CareLink(
          patientId: _p,
          caregiverId: _caregiver,
          patientName: 'Delta Four',
          caregiverName: '',
          relation: null,
          priority: 1,
          activatedAt: null),
    ];
    final messages = _Messages();
    final push = AlertPush(messages: messages, shower: _Shower(), log: (_) {});
    addTearDown(push.stop);
    await app(
        w,
        CaregiverMedsOpener(
          uid: _caregiver,
          isArabic: true,
          links: () => Stream.value(links),
          alarms: MedAlarmRepository(db: db),
          doses: MedDoseRepository(db: db),
          zone: riyadh,
          now: () => now,
          child: const Scaffold(body: Text('patients tab')),
        ));
    await push.start(isArabic: true);

    messages.opened.add(const RemoteMessage(
        data: {'type': 'munji_med', 'notice': 'med_missed', 'patientId': 'stranger'}));
    await settle(w);
    expect(find.byType(MedsScreen), findsNothing);

    messages.opened.add(const RemoteMessage(
        data: {'type': 'munji_med', 'notice': 'med_missed', 'patientId': _p}));
    await settle(w);
    final screen = w.widget<MedsScreen>(find.byType(MedsScreen));
    expect(screen.patientId, _p);
    // the caregiver's side: no SOS bar (29 Dec 2026, after openScreen)
    expect(find.byType(SosBar), findsNothing);
    expect(find.text('الأدوية · Delta Four'), findsOneWidget);
    expect(find.text('فاتت'), findsOneWidget);
  });
}
