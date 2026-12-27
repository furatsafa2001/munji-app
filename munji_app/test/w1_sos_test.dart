import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/l10n/alert_strings.dart';
import 'package:munji_app/l10n/sos_strings.dart';
import 'package:munji_app/screens/caregiver_alerts_screen.dart';
import 'package:munji_app/screens/caregivers_screen.dart';
import 'package:munji_app/screens/device_screen.dart';
import 'package:munji_app/screens/history_screen.dart';
import 'package:munji_app/screens/home_screen.dart';
import 'package:munji_app/screens/meds_screen.dart';
import 'package:munji_app/screens/patient_alerts_screen.dart';
import 'package:munji_app/screens/profile_screen.dart';
import 'package:munji_app/screens/sos_screen.dart';
import 'package:munji_app/services/account_service.dart';
import 'package:munji_app/services/med_alarms.dart';
import 'package:munji_app/widgets/ecg_paper.dart';
import 'package:munji_app/widgets/sos_bar.dart';
import 'package:munji_app/widgets/with_sos.dart';

import 'support/w1_fakes.dart';

/// W4-W6: the SOS bar under every screen the patient pushes, and under
/// none of the caregiver's (task W1, item 2).
void main() {
  const sos = SosStrings(true);
  const t = AlertStrings(true);
  late FakeFirebaseFirestore db;
  late FakeAuth auth;
  late FakeHistory history;
  late FakeEvents events;
  final now = DateTime.now();

  setUp(() async {
    await freshDevice();
    db = FakeFirebaseFirestore();
    auth = FakeAuth(patientA);
    history = FakeHistory(db, auth: auth);
    await addRecording(db, patientA, 'manual1', 'manual', now.subtract(const Duration(hours: 1)));
    await addRecording(db, patientA, 'strip1', 'event', now.subtract(const Duration(hours: 2)));
    events = FakeEvents({
      patientA: [
        event(patientA, 'e1', 'asystole', AlertTier.emergent,
            now.subtract(const Duration(hours: 2)), stripId: 'strip1'),
      ],
    });
  });

  /// One SOS bar; one tap opens one SosScreen; two quick taps open one.
  Future<void> checkSos(WidgetTester w, String where) async {
    expect(find.byType(SosBar), findsOneWidget, reason: where);
    final button = find.descendant(
        of: find.byType(SosBar), matching: find.byType(ElevatedButton));
    for (final taps in [1, 2]) {
      await w.tap(button);
      if (taps == 2) await w.tap(button, warnIfMissed: false);
      await w.pump();
      await w.pump(const Duration(milliseconds: 400));
      expect(find.byType(SosScreen, skipOffstage: false), findsOneWidget,
          reason: '$where, $taps tap(s)');
      await w.tap(find.text(sos.cancel).last);
      await settle(w);
      expect(find.byType(SosScreen, skipOffstage: false), findsNothing,
          reason: where);
    }
  }

  /// The screen on top goes back, as its back arrow does.
  Future<void> back(WidgetTester w) async {
    w.state<NavigatorState>(find.byType(Navigator).first).pop();
    await settle(w);
  }

  Future<void> tapText(WidgetTester w, String text) async {
    await w.ensureVisible(find.text(text).last);
    await settle(w, 200);
    await w.tap(find.text(text).last);
    await settle(w);
  }

  // The patient's tabs are the patient's side, as PatientShell makes them.
  Widget home() => PatientSide(
        isArabic: true,
        child: HomeScreen(
          isArabic: true,
          fullName: 'Test Patient',
          onOpenCapture: () {},
          uid: patientA,
          history: history,
          events: events,
        ),
      );

  testWidgets('W4 from Home: past alerts, alert detail, its ECG; recordings, '
      'one recording, ECG zoom; device settings', (w) async {
    // Expected (before the first run): each of these screens, pushed from
    // Home (on the patient's side), has exactly one SOS bar; one tap on it
    // opens one SosScreen, and two quick taps open one (not two):
    //   My past alerts -> its alert -> "ECG at the alert" (Recording)
    //   My ECG recordings (History) -> a recording -> Zoom (EcgZoomScreen)
    //   the battery tile (Device settings)
    // Result: first run (26 Dec 2026): every SOS check up to the device
    // tile as expected (past alerts, alert detail, its ECG, history,
    // recording, zoom); then the test's own finder for the tile missed: the
    // fake patch had connected by then, so the battery icon was no longer
    // the "unknown" one. The finder now matches any battery icon; the checks
    // are the same. Second run: as expected.
    phone(w);
    await w.pumpWidget(app(home()));
    await settle(w);
    expect(find.byType(SosBar), findsNothing); // the tab's own is the shell's

    await tapText(w, t.myPastAlerts);
    expect(find.byType(PatientAlertsScreen), findsOneWidget);
    await checkSos(w, 'past alerts');
    await w.tap(find.text(t.forPatient('asystole', AlertTier.emergent)));
    await settle(w);
    expect(find.byType(AlertScreen), findsOneWidget);
    await checkSos(w, 'alert detail');
    await tapText(w, t.stripButton);
    expect(find.byType(RecordingScreen), findsOneWidget);
    await checkSos(w, 'alert ECG');
    for (var i = 0; i < 3; i++) {
      await back(w);
    }

    await tapText(w, 'تسجيلات التخطيط');
    expect(find.byType(HistoryScreen), findsOneWidget);
    await checkSos(w, 'history');
    await w.tap(find.byType(RecordingTile).first);
    await settle(w);
    expect(find.byType(RecordingScreen), findsOneWidget);
    await checkSos(w, 'recording');
    await tapText(w, 'تكبير');
    expect(find.byType(EcgZoomScreen), findsOneWidget);
    await checkSos(w, 'zoom');
    for (var i = 0; i < 3; i++) {
      await back(w);
    }

    await w.tap(batteryTile());
    await settle(w);
    expect(find.byType(DeviceScreen), findsOneWidget);
    await checkSos(w, 'device settings');
    await endTest(w);
  });

  testWidgets('W4 from Medicines and Profile: medicine form, device settings, '
      'my caregivers, add caregiver', (w) async {
    // Expected (before the first run): pushed from the patient's Medicines
    // tab, the medicine form; from the patient's Profile, Device settings,
    // My caregivers, and from there Add caregiver: each has exactly one SOS
    // bar; one tap opens one SosScreen; two quick taps open one.
    // Result: as expected, first run (26 Dec 2026).
    phone(w);
    await w.pumpWidget(app(PatientSide(
      isArabic: true,
      child: MedsScreen(
          isArabic: true, repository: MedAlarmRepository(db: db), uid: patientA),
    )));
    await settle(w);
    await tapText(w, 'إضافة دواء');
    expect(find.byType(MedFormScreen), findsOneWidget);
    await checkSos(w, 'medicine form');

    await db.doc('users/$patientA').set(
        {'role': 'patient', 'fullName': 'Test Patient', 'phone': '+966500000000'});
    await w.pumpWidget(const SizedBox());
    await w.pumpWidget(app(PatientSide(
      isArabic: true,
      child: ProfileScreen(
        isArabic: true,
        onLocaleChanged: (_) {},
        account: AccountService(auth: auth, db: db, push: FakePush()),
        links: FakeLinks(),
      ),
    )));
    await settle(w);
    await tapText(w, 'جهاز منجي');
    expect(find.byType(DeviceScreen), findsOneWidget);
    await checkSos(w, 'device settings (Profile)');
    await back(w);

    await tapText(w, 'المرافقون');
    expect(find.byType(CaregiversScreen), findsOneWidget);
    await checkSos(w, 'my caregivers');
    await tapText(w, 'إضافة مرافق');
    expect(find.byType(AddCaregiverScreen), findsOneWidget);
    await checkSos(w, 'add caregiver');
    await endTest(w);
  });

  testWidgets('W5 the caregiver: History, Recording, Medicines, AlertScreen '
      'have no SOS bar', (w) async {
    // Expected (before the first run): on the caregiver's side (no
    // PatientSide above): the patient's History, a Recording from it,
    // Medicines and its form, the Alerts tab and an AlertScreen from it:
    // no SosBar on any. The caregiver's AlertScreen still has its
    // "on my way" button.
    // Result: as expected, first run (26 Dec 2026).
    phone(w);
    await w.pumpWidget(app(HistoryScreen(
        isArabic: true, fullName: 'Test Patient', patientId: patientA, repository: history)));
    await settle(w);
    expect(find.byType(RecordingTile), findsWidgets);
    expect(find.byType(SosBar), findsNothing, reason: 'history');
    await w.tap(find.byType(RecordingTile).first);
    await settle(w);
    expect(find.byType(RecordingScreen), findsOneWidget);
    expect(find.byType(SosBar), findsNothing, reason: 'recording');

    await w.pumpWidget(const SizedBox());
    await w.pumpWidget(app(MedsScreen(
        isArabic: true,
        patientId: patientA,
        fullName: 'Test Patient',
        repository: MedAlarmRepository(db: db),
        uid: caregiverC)));
    await settle(w);
    expect(find.byType(SosBar), findsNothing, reason: 'medicines');
    await tapText(w, 'إضافة دواء');
    expect(find.byType(MedFormScreen), findsOneWidget);
    expect(find.byType(SosBar), findsNothing, reason: 'medicine form');

    await w.pumpWidget(const SizedBox());
    await w.pumpWidget(app(CaregiverAlertsScreen(
      isArabic: true,
      uid: caregiverC,
      links: () => Stream.value([link(patientA, 'Test Patient')]),
      events: events,
      history: history,
    )));
    await settle(w);
    expect(find.byType(SosBar), findsNothing, reason: 'alerts tab');
    await w.tap(find.textContaining(t.forCaregiver('asystole', AlertTier.emergent, 'Test')));
    await settle(w);
    expect(find.byType(AlertScreen), findsOneWidget);
    expect(find.byType(SosBar), findsNothing, reason: 'alert screen');
    expect(find.text(t.onMyWay), findsOneWidget);
    await endTest(w);
  });

  testWidgets('W6 the medicine form with the keyboard open: the field shows '
      'whole, the bar is under the keyboard; closed, the bar is back', (w) async {
    // Expected (before the first run): on a 360 x 740 screen, the patient's
    // medicine form, the name field focused, keyboard inset 300 px (its top
    // at y = 440): the name field's rectangle lies wholly above 440 and on
    // screen (so neither the keyboard nor the bar covers it); the SOS bar's
    // rectangle lies wholly below 440, under the keyboard (not visible),
    // as the tabs' bar does today. Keyboard closed (inset 0): the bar's
    // rectangle is wholly on screen (top >= 0, bottom <= 740), and the
    // name field's does not overlap it.
    // Result: as expected, first run (26 Dec 2026).
    phone(w);
    await w.pumpWidget(app(PatientSide(
      isArabic: true,
      child: MedsScreen(
          isArabic: true, repository: MedAlarmRepository(db: db), uid: patientA),
    )));
    await settle(w);
    await tapText(w, 'إضافة دواء');
    final name = find.byType(TextField).first;
    await w.showKeyboard(name);
    w.view.viewInsets = const FakeViewPadding(bottom: 300);
    addTearDown(w.view.resetViewInsets);
    await settle(w);

    const keyboardTop = 740.0 - 300;
    final field = w.getRect(name);
    final bar = w.getRect(find.byType(SosBar));
    expect(field.top, greaterThanOrEqualTo(0));
    expect(field.bottom, lessThanOrEqualTo(keyboardTop));
    expect(bar.top, greaterThanOrEqualTo(keyboardTop));
    expect(field.overlaps(bar), isFalse);

    w.view.viewInsets = FakeViewPadding.zero;
    await settle(w);
    final back = w.getRect(find.byType(SosBar));
    final fieldAfter = w.getRect(name);
    expect(back.top, greaterThanOrEqualTo(0));
    expect(back.bottom, lessThanOrEqualTo(740));
    expect(back.top, lessThan(keyboardTop + 300));
    expect(fieldAfter.overlaps(back), isFalse);
    await endTest(w);
  });
}
