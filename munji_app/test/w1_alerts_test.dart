import 'dart:io';

import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/l10n/alert_strings.dart';
import 'package:munji_app/screens/caregiver_alerts_screen.dart';
import 'package:munji_app/screens/caregiver_screens.dart';
import 'package:munji_app/screens/history_screen.dart';
import 'package:munji_app/screens/home_screen.dart';
import 'package:munji_app/screens/patient_alerts_screen.dart';
import 'package:munji_app/screens/sos_screen.dart' show AmbulanceButton;
import 'package:munji_app/services/alert_service.dart';
import 'package:munji_app/services/history_data.dart';
import 'package:munji_app/widgets/with_sos.dart';

import 'support/w1_fakes.dart';

/// W7-W9, W11, W12: the patient's past alerts, Home's two rows, one
/// patient's alerts for the caregiver, the directions text, and the
/// caregiver's last recording (task W1, items 3, 4, 5, 8, 9).
void main() {
  const t = AlertStrings(true);
  final now = DateTime.now();
  late FakeFirebaseFirestore db;
  late FakeAuth auth;
  late FakeHistory history;

  setUp(() async {
    await freshDevice();
    db = FakeFirebaseFirestore();
    auth = FakeAuth(patientA);
    history = FakeHistory(db, auth: auth);
  });

  testWidgets('W7 my past alerts: emergent and urgent, newest first; the '
      'detail has no caregiver action, and the ECG when there is one',
      (w) async {
    // Expected (before the first run): four fake events of the patient:
    // emergent asystole (newest, with stripId), urgent pause (taken by
    // "Carer"), tech check_patch, urgent AF/AFL (oldest, "I am fine").
    // Three rows, top to bottom: asystole, pause, AF/AFL, each by its
    // forPatient name; nothing of check_patch. Each row's line: asystole
    // "ما استلمه أحد من مرافقيك", pause "Carer استلم التنبيه ...", AF/AFL
    // "قلت إنك بخير". Tapping asystole opens AlertScreen for the patient:
    // its forPatient name, no "on my way" button, no AmbulanceButton, no
    // ambulance question, and the "ECG at the alert" button.
    // Result: as expected, first run (26 Dec 2026).
    final events = FakeEvents({
      patientA: [
        event(patientA, 'e1', 'asystole', AlertTier.emergent,
            now.subtract(const Duration(hours: 1)), stripId: 'strip1'),
        event(patientA, 'e2', 'pause', AlertTier.urgent,
            now.subtract(const Duration(hours: 2)),
            status: 'acknowledged',
            ack: AlertAck(by: caregiverC, byName: 'Carer', at: now.subtract(const Duration(hours: 2)))),
        event(patientA, 'e3', 'check_patch', AlertTier.tech,
            now.subtract(const Duration(hours: 3))),
        event(patientA, 'e4', 'AF/AFL', AlertTier.urgent,
            now.subtract(const Duration(hours: 4)), status: 'patient_ok'),
      ],
    });
    phone(w);
    await w.pumpWidget(app(PatientAlertsScreen(
        isArabic: true, uid: patientA, events: events, history: history)));
    await settle(w);

    final names = [
      t.forPatient('asystole', AlertTier.emergent),
      t.forPatient('pause', AlertTier.urgent),
      t.forPatient('AF/AFL', AlertTier.urgent),
    ];
    for (final n in names) {
      expect(find.text(n), findsOneWidget, reason: n);
    }
    expect(find.text(t.forPatient('check_patch', AlertTier.tech)), findsNothing);
    final ys = [for (final n in names) w.getTopLeft(find.text(n)).dy];
    expect(ys[0], lessThan(ys[1]));
    expect(ys[1], lessThan(ys[2]));
    expect(find.text(t.nobodyTookYours), findsOneWidget);
    expect(find.textContaining('Carer استلم التنبيه'), findsOneWidget);
    expect(find.text(t.youSaidFine), findsOneWidget);

    await w.tap(find.text(names[0]));
    await settle(w);
    expect(find.byType(AlertScreen), findsOneWidget);
    expect(w.widget<AlertScreen>(find.byType(AlertScreen)).forPatient, isTrue);
    expect(find.text(names[0]), findsOneWidget);
    expect(find.text(t.onMyWay), findsNothing);
    expect(find.byType(AmbulanceButton), findsNothing);
    expect(find.text(t.askAmbulance), findsNothing);
    expect(find.text(t.stripButton), findsOneWidget);
    await endTest(w);
  });

  testWidgets('W8 patient A\'s screen: the Alerts card opens A\'s alerts only',
      (w) async {
    // Expected (before the first run): CaregiverPatientScreen of patient A
    // (named "Aisha Test"), read from a fake Firestore that holds one
    // emergent asystole alert of A and one urgent pause alert of B ("Badr
    // Test"); the caregiver is linked to both. The Alerts card
    // ("التنبيهات") is there; a tap opens CaregiverAlertsScreen with
    // patientId A, headed "تنبيهات Aisha": A's asystole is listed, B's
    // pause is not.
    // Result: as expected, first run (26 Dec 2026).
    await addEvent(db, patientA, 'ea', 'asystole', 'emergent', now.subtract(const Duration(minutes: 30)));
    await addEvent(db, patientB, 'eb', 'pause', 'urgent', now.subtract(const Duration(minutes: 20)));
    final a = link(patientA, 'Aisha Test');
    final b = link(patientB, 'Badr Test');
    phone(w);
    await w.pumpWidget(app(CaregiverPatientScreen(
        link: a, isArabic: true, links: FakeLinks([a, b]), db: db)));
    await settle(w);

    final card = find.text(t.title);
    await w.ensureVisible(card);
    await settle(w, 200);
    expect(card, findsOneWidget);
    await w.tap(card);
    await settle(w);
    final screen = find.byType(CaregiverAlertsScreen);
    expect(screen, findsOneWidget);
    expect(w.widget<CaregiverAlertsScreen>(screen).patientId, patientA);
    expect(find.text(t.alertsOf('Aisha')), findsOneWidget);
    expect(find.textContaining(t.forCaregiver('asystole', AlertTier.emergent, 'Aisha')), findsOneWidget);
    expect(find.textContaining(t.forCaregiver('pause', AlertTier.urgent, 'Badr')), findsNothing);
    expect(find.textContaining('Badr'), findsNothing);
    await endTest(w);
  });

  testWidgets('W9 Home\'s two rows: my past alerts, and my own recordings',
      (w) async {
    // Expected (before the first run): Home shows "تنبيهاتي السابقة" and
    // "تسجيلات التخطيط". The first opens PatientAlertsScreen for the
    // patient's own uid; the second opens HistoryScreen with patientId
    // null (the signed-in patient's own), which lists the patient's manual
    // recording.
    // Result: as expected, first run (26 Dec 2026).
    await addRecording(db, patientA, 'manual1', 'manual', now.subtract(const Duration(hours: 1)));
    phone(w);
    await w.pumpWidget(app(PatientSide(
      isArabic: true,
      child: HomeScreen(
        isArabic: true,
        fullName: 'Test Patient',
        onOpenCapture: () {},
        uid: patientA,
        history: history,
        events: FakeEvents({}),
      ),
    )));
    await settle(w);
    for (final row in [t.myPastAlerts, 'تسجيلات التخطيط']) {
      expect(find.text(row), findsOneWidget, reason: row);
    }

    await w.tap(find.text(t.myPastAlerts));
    await settle(w);
    final alerts = find.byType(PatientAlertsScreen);
    expect(alerts, findsOneWidget);
    expect(w.widget<PatientAlertsScreen>(alerts).uid, patientA);
    w.state<NavigatorState>(find.byType(Navigator).first).pop();
    await settle(w);

    await w.tap(find.text('تسجيلات التخطيط'));
    await settle(w);
    final list = find.byType(HistoryScreen);
    expect(list, findsOneWidget);
    expect(w.widget<HistoryScreen>(list).patientId, isNull);
    expect(find.byType(RecordingTile), findsOneWidget);
    await endTest(w);
  });

  group('W11 the caregiver\'s directions name the real Profile row', () {
    // Expected (before the first run): the Profile row is "المرافقون" /
    // "My caregivers" (read from profile_screen.dart). Both directions, in
    // both languages, contain it: the empty card (read from the source:
    // its screen reads FirebaseAuth directly) and the code screen (shown).
    // Result: as expected, first run (26 Dec 2026).
    final profile = File('lib/screens/profile_screen.dart').readAsStringSync();
    final row = RegExp(r"title: widget\.isArabic \? '([^']+)' : '([^']+)',\s*"
            r"subtitle: widget\.isArabic\s*\? 'من يتابع حالتك'")
        .firstMatch(profile);

    test('the Profile row, and the empty card', () {
      expect(row, isNotNull);
      expect([row![1], row[2]], ['المرافقون', 'My caregivers']);
      final source = File('lib/screens/caregiver_screens.dart').readAsStringSync();
      final ar = RegExp(r"'(اطلب من المريض فتح منجي[^']*)'").firstMatch(source)![1]!;
      final en = RegExp(r"'(Ask the patient to open Munji[^']*)'").firstMatch(source)![1]!;
      expect(ar, contains(row[1]!));
      expect(en, contains(row[2]!));
    });

    for (final ar in [true, false]) {
      testWidgets('the code screen, ${ar ? 'ar' : 'en'}', (w) async {
        phone(w);
        await w.pumpWidget(app(EnterCodeScreen(isArabic: ar, links: FakeLinks()), ar: ar));
        await settle(w);
        expect(find.textContaining(ar ? 'حسابي ← ${row![1]}' : 'Profile, ${row![2]}'),
            findsOneWidget);
        await endTest(w);
      });
    }
  });

  test('W12 the caregiver\'s last recordings look past 12 example strips',
      () async {
    // Expected (before the first run): patient A has 3 manual recordings
    // (5, 6, 7 days ago) and 12 example strips newer than them (1 to 12
    // hours ago). latestForCaregiver(A) gives the 3 manual recordings,
    // newest first: m1, m2, m3. (Before the fix it took the newest 10,
    // all examples, and gave nothing.)
    // Result: as expected, first run (26 Dec 2026).
    for (var i = 1; i <= 3; i++) {
      await addRecording(db, patientA, 'm$i', 'manual', now.subtract(Duration(days: 4 + i)));
    }
    for (var i = 1; i <= 12; i++) {
      await addRecording(db, patientA, 'x$i', 'example', now.subtract(Duration(hours: i)));
    }
    final list = await HistoryRepository(db: db).latestForCaregiver(patientA).first;
    expect(list.map((r) => r.id), ['m1', 'm2', 'm3']);
  });
}
