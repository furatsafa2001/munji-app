import 'dart:async';

import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/services/med_alarms.dart';
import 'package:munji_app/services/med_reminders.dart';
import 'package:munji_app/services/med_schedule.dart';

class _FakeNotifier implements MedNotifier {
  final held = <int, String>{4101: 'monitoring'};
  final cancelled = <int>[];
  int scheduled = 0;
  bool on = true, exact = true, failSchedule = false;
  String zone = 'Asia/Riyadh';
  Completer<void>? gate; // holds schedule() open

  Set<int> get meds => held.keys.where(isMedReminderId).toSet();

  @override
  int? limit;
  @override
  Future<String> prepare() async => zone;
  @override
  Future<bool> notificationsOn() async => on;
  @override
  Future<bool> canBeExact() async => exact;
  @override
  Future<bool> askNotifications() async => on = true;
  @override
  Future<void> askExact() async => exact = true;
  @override
  Future<void> openSettings() async {}
  @override
  Future<Set<int>> pendingIds() async => held.keys.toSet();
  @override
  Future<Set<int>> shownIds() async => {4101};
  @override
  Future<void> cancel(int id) async {
    cancelled.add(id);
    held.remove(id);
  }

  @override
  Future<void> schedule(MedReminder r,
      {required bool isArabic, required bool exact}) async {
    await gate?.future;
    if (failSchedule) throw StateError('no');
    scheduled++;
    held[r.id] = '${reminderText(r, isArabic: isArabic)}|$exact';
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _FakeNotifier phone;
  late MedAlarmRepository repo;
  late MedReminders reminders;

  setUp(() {
    phone = _FakeNotifier();
    repo = MedAlarmRepository(db: FakeFirebaseFirestore());
    reminders = MedReminders(notifier: phone, repository: () => repo);
  });
  tearDown(() => reminders.stop());

  Future<MedAlarm> add(String name, {List<int> days = MedAlarm.allDays}) async =>
      (await repo.add(
        patientId: 'p',
        uid: 'p',
        role: 'patient',
        draft: MedDraft(medName: name, dose: 'حبة', timeLocal: '08:00', repeatDays: days),
      ))
          .alarm;

  Future<void> settle() async {
    await pumpEventQueue();
    await reminders.refresh();
  }

  test('follows every change: added, switched off, deleted', () async {
    reminders.start('p', isArabic: true);
    final a = await add('أسبرين');
    await add('Omega', days: [0, 2]);
    await settle();
    expect(phone.meds.length, 3);
    expect(phone.held.values, contains('وقت دواء أسبرين حبة|true'));

    await repo.setEnabled(a, uid: 'p', enabled: false);
    await settle();
    expect(phone.meds.length, 2);

    await repo.delete((await repo.watch('p').first).firstWhere((m) => m.medName == 'Omega'));
    await settle();
    expect(phone.meds, isEmpty);
  });

  test('sign-out cancels every medicine reminder and nothing else', () async {
    reminders.start('p', isArabic: true);
    await add('A');
    await add('B', days: [1, 2, 3]);
    await settle();
    expect(phone.meds.length, 4);

    await reminders.stop();
    expect(phone.held.keys, [4101]);
    expect(phone.cancelled, isNot(contains(4101)));

    await add('C'); // the old account's list no longer matters here
    await settle();
    expect(phone.meds, isEmpty);
  });

  test('sign-out also clears what an earlier run scheduled', () async {
    phone.held[medIdFirst + 8] = 'old';
    await reminders.stop();
    expect(phone.meds, isEmpty);
  });

  test('sign-out in the middle of scheduling leaves nothing behind', () async {
    await add('A');
    await add('B');
    phone.gate = Completer();
    reminders.start('p', isArabic: true);
    await pumpEventQueue(); // stuck inside the first schedule()
    final stopped = reminders.stop();
    phone.gate!.complete();
    await stopped;
    expect(phone.meds, isEmpty);
  });

  test('out and straight back in schedules again', () async {
    await add('A');
    phone.gate = Completer();
    reminders.start('p', isArabic: true);
    await pumpEventQueue();
    final stopped = reminders.stop();
    reminders.start('p', isArabic: true);
    phone.gate!.complete();
    await stopped;
    await settle();
    expect(phone.meds.length, 1);
  });

  test('unchanged medicines are not scheduled twice, nor their notification wiped', () async {
    reminders.start('p', isArabic: true);
    await add('A');
    await settle();
    final n = phone.scheduled;
    reminders.start('p', isArabic: true);
    reminders.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await settle();
    expect(phone.scheduled, n);
    await add('B');
    await settle();
    expect(phone.cancelled, isEmpty);
  });

  test('a new time zone, permission or language schedules again', () async {
    reminders.start('p', isArabic: true);
    await add('A');
    phone.exact = false;
    await settle();
    expect(phone.held.values, contains('وقت دواء A حبة|false'));
    expect(reminders.status.value.exact, isFalse);

    await reminders.askExact();
    expect(phone.held.values, contains('وقت دواء A حبة|true'));

    final n = phone.scheduled;
    phone.zone = 'Europe/London';
    await reminders.refresh();
    expect(phone.scheduled, n + 1);

    reminders.start('p', isArabic: false);
    await reminders.refresh();
    expect(phone.held.values, contains('Time for A حبة|true'));
  });

  test('past the limit, and on failure, the medicines are named', () async {
    phone.limit = 3;
    reminders.start('p', isArabic: true);
    await add('A', days: [0, 1, 2, 3, 4]);
    await settle();
    expect(phone.meds.length, 3);
    expect(reminders.status.value.notScheduled, {'A'});

    phone
      ..limit = null
      ..failSchedule = true;
    await reminders.refresh();
    expect(reminders.status.value.notScheduled, {'A'});
    phone.failSchedule = false; // the next look tries again
    await reminders.refresh();
    expect(phone.meds.length, 5);
    expect(reminders.status.value.notScheduled, isEmpty);
  });
}
