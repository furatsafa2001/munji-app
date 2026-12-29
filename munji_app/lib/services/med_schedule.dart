import 'med_alarms.dart';

/// Turns medicines into the notifications the phone should hold. No Flutter
/// and no plugin here, so all of it is tested directly.

/// One repeating notification: daily, or weekly on one day.
class MedReminder {
  const MedReminder({
    required this.id,
    required this.medName,
    required this.dose,
    required this.weekday,
    required this.hour,
    required this.minute,
    this.patientId = '',
    this.medKey = '',
  });

  final int id;
  final String medName;
  final String dose;

  /// Dart's `DateTime.monday` (1) to `DateTime.sunday` (7); null is daily.
  final int? weekday;
  final int hour;
  final int minute;

  /// Whose and which: "أخذته" on the reminder records this dose.
  final String patientId;
  final String medKey;

  /// The next time it fires, strictly after [now], on the same wall clock.
  DateTime nextAfter(DateTime now) {
    for (var i = 0; i <= 7; i++) {
      // the constructor, not add(): a day is not always 24 hours
      final t = DateTime(now.year, now.month, now.day + i, hour, minute);
      if (t.isAfter(now) && (weekday == null || t.weekday == weekday)) return t;
    }
    throw StateError('no such weekday: $weekday');
  }

  @override
  String toString() => '$id|$patientId|$medKey|$medName|$dose|$weekday|$hour:$minute';
}

/// The ids medicines own: 2^30 up to 2^31 - 1. The monitoring notification
/// (MonitorService, 4101) is far below.
const int medIdFirst = 1 << 30;
const int medIdLast = 0x7FFFFFFF;
const int _slots = 1 << 27; // 8 ids each: daily, then one per weekday

bool isMedReminderId(int id) => id >= medIdFirst && id <= medIdLast;

/// iOS keeps 64 pending local notifications per app and drops the rest.
const int iosPendingLimit = 64;

/// 0 (Sunday) to 6 as stored, to Dart's 1 (Monday) to 7 (Sunday).
int dartWeekday(int jsDay) => jsDay == 0 ? DateTime.sunday : jsDay;

int _hash(String s) {
  // FNV-1a. String.hashCode may change between runs; these ids may not.
  var h = 0x811C9DC5;
  for (final c in s.codeUnits) {
    h = ((h ^ c) * 0x01000193) & 0xFFFFFFFF;
  }
  return h;
}

/// Every notification for the switched-on medicines.
///
/// Ids come from the medicine's key and the day, so they are the same on
/// every run. Pass the switched-off medicines too: if two keys ever hash
/// alike the second takes the next slot, and which one is second must not
/// depend on a switch.
List<MedReminder> planReminders(Iterable<MedAlarm> alarms,
    {int Function(String key) hash = _hash}) {
  final sorted = [...alarms]..sort((a, b) => a.medKey.compareTo(b.medKey));
  final taken = <int>{};
  final out = <MedReminder>[];
  for (final a in sorted) {
    var slot = hash(a.medKey) % _slots;
    while (!taken.add(slot)) {
      slot = (slot + 1) % _slots;
    }
    final time = a.time;
    if (!a.enabled || time == null) continue;
    final List<int?> days = a.everyDay
        ? const [null]
        : [for (final d in a.repeatDays) dartWeekday(d)];
    for (final day in days) {
      out.add(MedReminder(
        id: medIdFirst + slot * 8 + (day ?? 0),
        medName: a.medName,
        dose: a.dose,
        weekday: day,
        hour: time.hour,
        minute: time.minute,
        patientId: a.patientId,
        medKey: a.medKey,
      ));
    }
  }
  return out;
}

/// The [limit] reminders that fire soonest, and those left out.
({List<MedReminder> kept, List<MedReminder> dropped}) soonest(
    List<MedReminder> all, DateTime now, int limit) {
  if (all.length <= limit) return (kept: all, dropped: const []);
  final sorted = [...all]..sort((a, b) {
      final t = a.nextAfter(now).compareTo(b.nextAfter(now));
      return t != 0 ? t : a.id.compareTo(b.id);
    });
  return (kept: sorted.sublist(0, limit), dropped: sorted.sublist(limit));
}
