import 'dart:async';

import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/services/alert_push.dart';
import 'package:munji_app/services/alert_service.dart';
import 'package:munji_app/services/local_notifications.dart';

// Task 10, part 3: a caregiver presses the push of an alert, or gets one
// while the app is open. Above each test: what it should do, written before
// the first run. Below the expectation: what the run gave.

const _patient = 'p_patient';
const _event = '0123456789abcdef0123456789abcdef';

RemoteMessage _push({String notice = 'alert', String tier = 'emergent'}) =>
    RemoteMessage(
      data: {
        'type': 'munji_alert',
        'notice': notice,
        'patientId': _patient,
        'eventId': _event,
        'kind': tier == 'tech' ? 'check_patch' : 'VF/VT',
        'tier': tier,
      },
      notification: const RemoteNotification(
          title: 'Emergency alert: Alpha', body: 'Life-threatening heartbeat'),
    );

class _FakeMessages implements AlertMessages {
  RemoteMessage? initial;
  final opened = StreamController<RemoteMessage>.broadcast();
  final foreground = StreamController<RemoteMessage>.broadcast();
  int permissions = 0;

  @override
  Future<RemoteMessage?> getInitialMessage() async => initial;
  @override
  Stream<RemoteMessage> get onMessageOpenedApp => opened.stream;
  @override
  Stream<RemoteMessage> get onMessage => foreground.stream;
  @override
  Future<void> requestPermission() async => permissions++;
}

class _FakeShower implements AlertPushShower {
  final shown = <({AlertRef ref, String title, String body, bool high})>[];
  String? launch;
  int prepared = 0;

  @override
  Future<void> prepare({required bool isArabic}) async => prepared++;
  @override
  Future<void> show(AlertRef ref,
          {required String title,
          required String body,
          required bool high,
          required bool isArabic}) async =>
      shown.add((ref: ref, title: title, body: body, high: high));
  @override
  Future<String?> launchPayload() async => launch;
}

void main() {
  late _FakeMessages messages;
  late _FakeShower shower;
  late List<AlertRef> opened;
  late AlertPush push;

  setUp(() {
    messages = _FakeMessages();
    shower = _FakeShower();
    opened = [];
    push = AlertPush(
      messages: messages,
      shower: shower,
      open: (p, e) => opened.add((patientId: p, eventId: e)),
      log: (_) {},
    );
  });

  tearDown(() => push.stop());

  const ref = (patientId: _patient, eventId: _event);

  // P6. Expected: pressing the push opens that alert when the app was
  // closed (getInitialMessage), in the background (onMessageOpenedApp),
  // and open (the notification the app showed, also when that one started
  // the app). A message that is not an alert's opens nothing.
  // Result: passed on the first run (26 December 2026).
  group('P6: pressing the push opens the alert', () {
    test('the app was closed', () async {
      messages.initial = _push();
      await push.start(isArabic: true);
      expect(opened, [ref]);
    });

    test('in the background', () async {
      await push.start(isArabic: true);
      messages.opened.add(_push(notice: 'resend'));
      await Future<void>.delayed(Duration.zero);
      expect(opened, [ref]);
    });

    test('open: the push the app showed is pressed', () async {
      await push.start(isArabic: false);
      messages.foreground.add(_push());
      await Future<void>.delayed(Duration.zero);
      expect(shower.shown.single.ref, ref);
      expect(LocalNotifications.onPushPressed, isNotNull);
      expect(LocalNotifications.onPushPressed!(alertPushPayload(ref)), isTrue);
      expect(opened, [ref]);
    });

    test('the push the app showed started it', () async {
      shower.launch = alertPushPayload(ref);
      await push.start(isArabic: true);
      expect(opened, [ref]);
    });

    test('not an alert push: nothing opens', () async {
      messages.initial = RemoteMessage(data: const {'type': 'other'});
      await push.start(isArabic: true);
      messages.opened.add(RemoteMessage(data: const {'patientId': _patient}));
      await Future<void>.delayed(Duration.zero);
      expect(opened, isEmpty);
      expect(push.pressed('{"type":"alert","eventId":"x"}'), isFalse);
      expect(push.pressed('not json'), isFalse);
    });
  });

  // P7. Expected: a push while the app is open is shown by the app, on the
  // munji_alerts channel: at full importance for an alert, at the default
  // one for a device notice. The channel is made at start, and the
  // permission asked.
  // Result: passed on the first run (26 December 2026).
  test('P7: a push while the app is open, on munji_alerts', () async {
    await push.start(isArabic: true);
    expect(shower.prepared, 1);
    expect(messages.permissions, 1);

    messages.foreground.add(_push());
    messages.foreground.add(_push(notice: 'tech', tier: 'tech'));
    await Future<void>.delayed(Duration.zero);
    expect(shower.shown.map((s) => (s.title, s.high)),
        [('Emergency alert: Alpha', true), ('Emergency alert: Alpha', false)]);

    final high = alertPushDetails(isArabic: true, high: true, body: 'b').android!;
    final low = alertPushDetails(isArabic: false, high: false, body: 'b').android!;
    expect(high.channelId, 'munji_alerts');
    expect(low.channelId, 'munji_alerts');
    expect(high.importance, Importance.max);
    expect(low.importance, Importance.defaultImportance);
    expect(high.visibility, NotificationVisibility.public);
  });

  // Expected: once stopped (no longer a caregiver), pushes are neither shown
  // nor opened, and the press listener is gone.
  // Result: passed on the first run (26 December 2026).
  test('stop: nothing more is shown or opened', () async {
    await push.start(isArabic: true);
    push.stop();
    messages.foreground.add(_push());
    messages.opened.add(_push());
    await Future<void>.delayed(Duration.zero);
    expect(shower.shown, isEmpty);
    expect(opened, isEmpty);
    expect(LocalNotifications.onPushPressed, isNull);
  });

  // ---------------------------------------------------------------- M13
  // A missed dose (dec27, part 3): data {type: munji_med, notice:
  // med_missed, patientId}, without a dose id.

  group('M13: a missed-dose push opens that patient\'s medicines', () {
    late List<String> meds;
    late List<({String patientId, String title, String body})> medShown;
    late AlertPush medPush;

    RemoteMessage missed(String patientId) => RemoteMessage(
          data: {'type': 'munji_med', 'notice': 'med_missed', 'patientId': patientId},
          notification: const RemoteNotification(
              title: 'Missed dose: Alpha', body: 'Due 8:00 AM, not marked as taken.'),
        );

    setUp(() {
      meds = [];
      medShown = [];
      medPush = AlertPush(
        messages: messages,
        shower: shower,
        medShower: _FakeMedShower(medShown),
        open: (p, e) => opened.add((patientId: p, eventId: e)),
        openMedicines: meds.add,
        log: (_) {},
      );
    });

    tearDown(() => medPush.stop());

    // Expected: pressed when the app was closed, in the background, and
    // the one the app showed while open (also when it started the app):
    // the medicines of patient p1 each time, and no alert opens.
    // Result: passed on the first run (27 Dec 2026).
    test('pressed: closed, background, open', () async {
      messages.initial = missed(_patient);
      await medPush.start(isArabic: true);
      expect(meds, [_patient]);

      messages.opened.add(missed(_patient));
      await Future<void>.delayed(Duration.zero);
      expect(meds, [_patient, _patient]);

      expect(LocalNotifications.onPushPressed!(medPushPayload(_patient)), isTrue);
      expect(meds, [_patient, _patient, _patient]);
      expect(opened, isEmpty);
    });

    // Expected: the payload the app showed, when its press started the app.
    // Result: passed on the first run (27 Dec 2026).
    test('the shown one started the app', () async {
      shower.launch = medPushPayload(_patient);
      await medPush.start(isArabic: true);
      expect(meds, [_patient]);
      expect(opened, isEmpty);
    });

    // Expected: while the app is open it is shown by the app (title and
    // body as sent), not as an alert, and nothing opens by itself.
    // Result: passed on the first run (27 Dec 2026).
    test('while open: shown, at normal priority, by the medicine shower', () async {
      await medPush.start(isArabic: false);
      messages.foreground.add(missed(_patient));
      await Future<void>.delayed(Duration.zero);
      expect(medShown, [
        (patientId: _patient, title: 'Missed dose: Alpha', body: 'Due 8:00 AM, not marked as taken.')
      ]);
      expect(shower.shown, isEmpty);
      expect(meds, isEmpty);
    });

    // Expected: no patient, an empty one, or another type: nothing opens;
    // an alert push still opens its alert as before.
    // Result: passed on the first run (27 Dec 2026).
    test('not a missed dose: nothing; an alert: as before', () async {
      await medPush.start(isArabic: true);
      messages.opened.add(RemoteMessage(data: const {'type': 'munji_med'}));
      messages.opened.add(RemoteMessage(data: const {'type': 'munji_med', 'patientId': ''}));
      messages.opened.add(_push());
      await Future<void>.delayed(Duration.zero);
      expect(meds, isEmpty);
      expect(opened, [ref]);
      expect(medPatientOfPayload('{"type":"munji_med"}'), isNull);
      expect(medPatientOfPayload('not json'), isNull);
    });
  });
}

class _FakeMedShower implements MedPushShower {
  _FakeMedShower(this.shown);

  final List<({String patientId, String title, String body})> shown;

  @override
  Future<void> showMed(String patientId,
          {required String title, required String body, required bool isArabic}) async =>
      shown.add((patientId: patientId, title: title, body: body));
}
