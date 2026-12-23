import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/services/med_alarms.dart';
import 'package:munji_app/services/med_schedule.dart';

MedAlarm med(String name,
        {String time = '08:05', List<int> days = MedAlarm.allDays, bool enabled = true}) =>
    MedAlarm(
      id: 'p_${medKey(name)}',
      patientId: 'p',
      medKey: medKey(name),
      medName: name,
      dose: '',
      timeLocal: time,
      repeatDays: days,
      enabled: enabled,
    );

void main() {
  test('every day: one daily reminder', () {
    final r = planReminders([med('Aspirin')]).single;
    expect(r.weekday, isNull);
    expect([r.hour, r.minute], [8, 5]);
  });

  test('chosen days: one each, 0 is Sunday', () {
    final plan = planReminders([med('Aspirin', days: [0, 1, 6])]);
    expect(plan.map((r) => r.weekday),
        [DateTime.sunday, DateTime.monday, DateTime.saturday]);
  });

  test('all seven stored days map to the right name', () {
    expect([for (var d = 0; d < 7; d++) dartWeekday(d)], [
      DateTime.sunday, DateTime.monday, DateTime.tuesday, DateTime.wednesday,
      DateTime.thursday, DateTime.friday, DateTime.saturday,
    ]);
  });

  test('off, impossible time, or no days: nothing', () {
    expect(
        planReminders([
          med('A', enabled: false),
          med('B', time: '29:00'),
          med('C', days: const []),
        ]),
        isEmpty);
  });

  test('ids are fixed values', () {
    // Written out: a change here would strand reminders already scheduled.
    final plan = planReminders([med('Aspirin 100 mg'), med('أسبرين', days: [0, 5])]);
    expect({for (final r in plan) '${r.medName}/${r.weekday}': r.id}, _knownIds);
  });

  test('ids do not depend on order or on other medicines', () {
    final a = med('Aspirin'), b = med('Omega', days: [1, 2]), c = med('Metformin');
    Set<int> ids(List<MedAlarm> l, String name) =>
        {for (final r in planReminders(l)) if (r.medName == name) r.id};
    expect(ids([a, b, c], 'Omega'), ids([c, b], 'Omega'));
    expect(ids([a, b, c], 'Omega'), ids([b], 'Omega'));
  });

  test('ids are unique, in range, and clear of the monitoring notification', () {
    final plan = planReminders([
      for (var i = 0; i < 500; i++) med('med $i', days: [0, 1, 2, 3, 4, 5]),
      for (var i = 0; i < 500; i++) med('daily $i'),
    ]);
    expect(plan.length, 3500);
    expect({for (final r in plan) r.id}.length, 3500);
    expect(plan.every((r) => isMedReminderId(r.id) && r.id <= 0x7FFFFFFF), isTrue);
    expect(isMedReminderId(4101), isFalse);
  });

  test('two keys with the same hash still get different ids', () {
    for (final hash in [7, (1 << 27) - 1]) {
      List<MedReminder> plan(bool aOn) => planReminders(
          [med('A', enabled: aOn), med('B', days: [0, 3])],
          hash: (_) => hash);
      final both = plan(true);
      expect({for (final r in both) r.id}.length, 3);
      expect(both.every((r) => isMedReminderId(r.id)), isTrue);
      // switching A off does not move B
      expect(plan(false).map((r) => r.id), both.skip(1).map((r) => r.id));
    }
  });

  group('next time', () {
    final wed = DateTime(2026, 12, 23, 8, 5); // a Wednesday
    test('daily: later today, else tomorrow', () {
      final r = planReminders([med('A')]).single;
      expect(r.nextAfter(wed.subtract(const Duration(seconds: 1))), wed);
      expect(r.nextAfter(wed), DateTime(2026, 12, 24, 8, 5));
    });
    test('weekly: the same day next week once it has passed', () {
      final r = planReminders([med('A', days: [3])]).single;
      expect(r.nextAfter(wed), DateTime(2026, 12, 30, 8, 5));
      final sun = planReminders([med('A', days: [0])]).single;
      expect(sun.nextAfter(wed), DateTime(2026, 12, 27, 8, 5));
    });
  });

  test('past the iPhone limit the soonest are kept and the rest named', () {
    final now = DateTime(2026, 12, 23, 12);
    final all = planReminders([
      for (var i = 0; i < 11; i++) med('m$i', days: [0, 1, 2, 3, 4, 5]),
      med('daily'),
    ]);
    expect(all.length, 67);
    final r = soonest(all, now, iosPendingLimit);
    expect(r.kept.length, 64);
    expect(r.dropped.length, 3);
    expect(r.kept.any((x) => x.medName == 'daily'), isTrue);
    final last = r.kept.map((x) => x.nextAfter(now)).reduce((a, b) => a.isAfter(b) ? a : b);
    expect(r.dropped.every((x) => !x.nextAfter(now).isBefore(last)), isTrue);
    expect(soonest(all, now, 67).dropped, isEmpty);
  });
}

const _knownIds = {
  'Aspirin 100 mg/null': 1770339824,
  'أسبرين/7': 1831786343,
  'أسبرين/5': 1831786341,
};
