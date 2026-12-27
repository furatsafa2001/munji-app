import 'dart:io';

import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/l10n/alert_strings.dart';
import 'package:munji_app/screens/capture_screen.dart';
import 'package:munji_app/screens/caregiver_alerts_screen.dart';
import 'package:munji_app/screens/caregiver_screens.dart';
import 'package:munji_app/screens/home_screen.dart';
import 'package:munji_app/screens/patient_alerts_screen.dart';
import 'package:munji_app/widgets/open_screen.dart';
import 'package:munji_app/widgets/with_sos.dart';

import 'support/w1_fakes.dart';

/// W10: a quick double tap pushes one screen, not two (task W1, item 7).
void main() {
  const t = AlertStrings(true);
  final now = DateTime.now();
  late FakeFirebaseFirestore db;
  late FakeAuth auth;
  late FakeHistory history;
  late PushCounter pushes;

  setUp(() async {
    await freshDevice();
    db = FakeFirebaseFirestore();
    auth = FakeAuth(patientA);
    history = FakeHistory(db, auth: auth);
    pushes = PushCounter();
    await addRecording(db, patientA, 'manual1', 'manual', now.subtract(const Duration(hours: 1)));
  });

  /// The entry's own tap handler (the InkWell or GestureDetector it sits
  /// in), run twice in the
  /// same frame (0 ms apart, so within 50 ms), then the screen settles.
  /// Two real taps in one frame do not do: the Navigator stops pointers
  /// right after a push, until the next frame, so the second never reaches
  /// the entry. A second tap a frame later lands on the new screen in a
  /// test, but on a phone it can land on the old one while the new one is
  /// still sliding in. Running the handler twice is what the guard must
  /// stop.
  Future<void> doubleTap(WidgetTester w, Finder target) async {
    await w.ensureVisible(target);
    await settle(w, 200);
    final handler = find
        .ancestor(
            of: target,
            matching: find.byWidgetPredicate((w) =>
                (w is InkWell && w.onTap != null) ||
                (w is GestureDetector && w.onTap != null)))
        .first;
    final tile = w.widget(handler);
    final onTap = tile is InkWell ? tile.onTap! : (tile as GestureDetector).onTap!;
    onTap();
    onTap();
    await settle(w);
  }

  Future<void> back(WidgetTester w) async {
    w.state<NavigatorState>(find.byType(Navigator).first).pop();
    await settle(w);
  }

  testWidgets('W10 openScreen: two calls in a row push one screen; then it '
      'opens again, and the pushed screen can open its own', (w) async {
    // Expected (before the first run): two openScreen calls in the same
    // frame push 1 screen. Once it has slid in, a call from it pushes a
    // second one (2 in all); after going back to the first page, a new
    // call pushes again (3 in all).
    // Result: first run (26 Dec 2026): DIFFERS. 2 screens pushed, not 1.
    // Right after push(), the route's animation is still a proxy of an
    // always-complete one (its controller is attached on the next frame), so
    // openScreen released its guard at once. Stopped and reported.
    // Second run, after the fix (the guard is checked after the first frame):
    // as expected. With the first run's guard put back for a moment: 2, so
    // this check catches it.
    phone(w);
    late BuildContext page;
    await w.pumpWidget(app(Builder(builder: (c) {
      page = c;
      return const Scaffold(body: Text('HOME'));
    }), observers: [pushes]));
    late BuildContext inner;
    Widget screen(String name) => Builder(builder: (c) {
          inner = c;
          return Scaffold(body: Text(name));
        });
    openScreen<void>(page, (_) => screen('ONE'));
    openScreen<void>(page, (_) => screen('ONE'));
    await settle(w);
    expect(pushes.screens, 1);
    openScreen<void>(inner, (_) => screen('TWO'));
    await settle(w);
    expect(pushes.screens, 2);
    await back(w);
    await back(w);
    openScreen<void>(page, (_) => screen('ONE'));
    await settle(w);
    expect(pushes.screens, 3);
    await endTest(w);
  });

  testWidgets('W10 openScreen with animations off: two calls push one screen',
      (w) async {
    // Expected (before the first run): with the phone's "remove animations"
    // setting on (MediaQuery disableAnimations: true), two openScreen calls
    // in the same frame push 1 screen; once it shows, a call from it pushes
    // a second one (2 in all).
    // Result: as expected, first run (27 Dec 2026). With the first run's
    // broken guard put back for a moment: 2 screens, so it catches it.
    w.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(w.platformDispatcher.clearAccessibilityFeaturesTestValue);
    phone(w);
    late BuildContext page;
    await w.pumpWidget(app(Builder(builder: (c) {
      page = c;
      return const Scaffold(body: Text('HOME'));
    }), observers: [pushes]));
    expect(MediaQuery.of(page).disableAnimations, isTrue);
    late BuildContext inner;
    Widget screen(String name) => Builder(builder: (c) {
          inner = c;
          return Scaffold(body: Text(name));
        });
    openScreen<void>(page, (_) => screen('ONE'));
    openScreen<void>(page, (_) => screen('ONE'));
    await settle(w);
    expect(pushes.screens, 1);
    openScreen<void>(inner, (_) => screen('TWO'));
    await settle(w);
    expect(pushes.screens, 2);
    await endTest(w);
  });

  testWidgets('W10 Home: the device tile, my past alerts, my recordings',
      (w) async {
    // Expected (before the first run): each entry, double tapped within
    // 50 ms, pushes exactly 1 screen (1, then 2, then 3 in all, going back
    // in between).
    // Changed after the first run, with approval: the entry's tap handler
    // now runs twice in the same frame (the two taps were 30 ms apart, with
    // a frame between, and the second could land on the new screen, so the
    // check passed even with the guard broken). Expected the same: 1
    // screen per entry; and with the first run's broken guard, 2.
    // Result: as expected, first run (26 Dec 2026).
    // (That first run was with the old taps and the broken guard.) Second
    // run, after the fix and with the handler run twice in one frame: as
    // expected. With the first run's guard put back for a moment: 2 screens.
    phone(w);
    await w.pumpWidget(app(
      PatientSide(
        isArabic: true,
        child: HomeScreen(
          isArabic: true,
          fullName: 'Test Patient',
          onOpenCapture: () {},
          uid: patientA,
          history: history,
          events: FakeEvents({}),
        ),
      ),
      observers: [pushes],
    ));
    await settle(w);
    var expected = 0;
    for (final entry in [
      batteryTile(),
      find.text(t.myPastAlerts),
      find.text('تسجيلات التخطيط'),
    ]) {
      await doubleTap(w, entry);
      expect(pushes.screens, ++expected, reason: '$entry');
      await back(w);
    }
    await endTest(w);
  });

  testWidgets('W10 Monitor: "See all"', (w) async {
    // Expected (before the first run): double tapped, Monitor's "عرض
    // السجل" pushes 1 screen.
    // Changed after the first run, with approval: the entry's tap handler
    // now runs twice in the same frame (the two taps were 30 ms apart, with
    // a frame between, and the second could land on the new screen, so the
    // check passed even with the guard broken). Expected the same: 1
    // screen per entry; and with the first run's broken guard, 2.
    // Result: first run (26 Dec 2026): did not reach its check. Monitor's
    // "See all" builds HistoryScreen without a repository, so it makes
    // HistoryRepository() on Firebase (CaptureScreen does not pass its own
    // on). Stopped and reported.
    // Second run, after the fix (Monitor passes its repository on), and with
    // the handler run twice in one frame: as expected. With the first run's
    // guard put back for a moment: 2 screens.
    phone(w);
    await w.pumpWidget(app(
      PatientSide(isArabic: true, child: CaptureScreen(isArabic: true, history: history)),
      observers: [pushes],
    ));
    await settle(w);
    await doubleTap(w, find.text('عرض السجل'));
    expect(pushes.screens, 1);
    await endTest(w);
  });

  testWidgets('W10 the caregiver: the Alerts tab\'s alert; the patient\'s '
      'recordings, reports, medicines and alerts cards', (w) async {
    // Expected (before the first run): double tapped, the alert on the
    // Alerts tab pushes 1 screen; on patient A's screen, each of the four
    // cards (ECG recordings, Reports, Medicines, Alerts) pushes 1 screen
    // (2, 3, 4, 5 in all, going back in between).
    // Changed after the first run, with approval: the entry's tap handler
    // now runs twice in the same frame (the two taps were 30 ms apart, with
    // a frame between, and the second could land on the new screen, so the
    // check passed even with the guard broken). Expected the same: 1
    // screen per entry; and with the first run's broken guard, 2.
    // Result: as expected, first run (26 Dec 2026).
    // (That first run was with the old taps and the broken guard.) Second
    // run, after the fix and with the handler run twice in one frame: as
    // expected. With the first run's guard put back for a moment: 2 screens.
    final a = link(patientA, 'Aisha Test');
    final events = FakeEvents({
      patientA: [
        event(patientA, 'e1', 'asystole', AlertTier.emergent, now.subtract(const Duration(hours: 1))),
      ],
    });
    phone(w);
    await w.pumpWidget(app(
      CaregiverAlertsScreen(
          isArabic: true,
          uid: caregiverC,
          links: () => Stream.value([a]),
          events: events,
          history: history),
      observers: [pushes],
    ));
    await settle(w);
    await doubleTap(w, find.textContaining(t.forCaregiver('asystole', AlertTier.emergent, 'Aisha')));
    expect(pushes.screens, 1);

    await w.pumpWidget(const SizedBox());
    await w.pumpWidget(app(
      CaregiverPatientScreen(link: a, isArabic: true, links: FakeLinks([a]), db: db),
      observers: [pushes],
    ));
    await settle(w);
    var expected = 1;
    for (final card in ['تسجيلات تخطيط القلب', 'التقارير', 'الأدوية', t.title]) {
      await doubleTap(w, find.text(card));
      expect(pushes.screens, ++expected, reason: card);
      await back(w);
    }
    await endTest(w);
  });

  testWidgets('W10 my past alerts: an alert', (w) async {
    // Expected (before the first run): double tapped, a row of my past
    // alerts pushes 1 screen.
    // Changed after the first run, with approval: the entry's tap handler
    // now runs twice in the same frame (the two taps were 30 ms apart, with
    // a frame between, and the second could land on the new screen, so the
    // check passed even with the guard broken). Expected the same: 1
    // screen per entry; and with the first run's broken guard, 2.
    // Result: as expected, first run (26 Dec 2026).
    // (That first run was with the old taps and the broken guard.) Second
    // run, after the fix and with the handler run twice in one frame: as
    // expected. With the first run's guard put back for a moment: 2 screens.
    final events = FakeEvents({
      patientA: [
        event(patientA, 'e1', 'asystole', AlertTier.emergent, now.subtract(const Duration(hours: 1))),
      ],
    });
    phone(w);
    await w.pumpWidget(app(
      PatientAlertsScreen(isArabic: true, uid: patientA, events: events, history: history),
      observers: [pushes],
    ));
    await settle(w);
    await doubleTap(w, find.text(t.forPatient('asystole', AlertTier.emergent)));
    expect(pushes.screens, 1);
    await endTest(w);
  });

  test('W10 the patient card opens through openScreen', () {
    // Expected (before the first run): the caregiver's patient card
    // (_PatientCard; its home screen reads FirebaseAuth directly, so it is
    // not pumped here) opens CaregiverPatientScreen through openScreen,
    // and no Navigator.push is left in that card.
    // Result: as expected, first run (26 Dec 2026).
    final source = File('lib/screens/caregiver_screens.dart').readAsStringSync();
    final start = source.indexOf('class _PatientCard');
    final end = source.indexOf('\nclass ', start + 1);
    final card = source.substring(start, end);
    expect(card, contains('openScreen<void>('));
    expect(card, contains('CaregiverPatientScreen(link: link'));
    expect(card, isNot(contains('Navigator.of(context).push(')));
  });
}
