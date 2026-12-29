import 'dart:convert';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_timezone/flutter_timezone.dart';
import 'package:timezone/data/latest_all.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;

import 'med_alarms.dart';

/// The doses of the day, and "أخذته" / "Taken": `medDoses/{doseId}`.
///
/// A dose's id is made on the patient's clock, as the server makes it
/// (munji-backend2/functions/src/medTime.js): the same dose is one document
/// whoever presses, and the server's missed-dose check finds it.

/// The team's decision, as `MED_RULES.missedAfterMin` in medTime.js: not
/// marked within 30 minutes of its time is missed. Change both or neither.
const missedAfter = Duration(minutes: 30);

/// A dose record is kept this long after its time (TTL on `expireAt`). The
/// rules check exactly this, as medTime.js writes it.
const doseKeep = Duration(days: 90);

/// The zone when the patient has none (as medTime.js's DEFAULT_ZONE).
const defaultZone = 'Asia/Riyadh';

String _two(int n) => n.toString().padLeft(2, '0');

/// `{patientId}_{medKey}_{yyyyMMdd}_{HHmm}`, [local] on the patient's clock.
String doseIdOf(String patientId, String medKey, DateTime local) =>
    '${patientId}_${medKey}_${local.year}${_two(local.month)}${_two(local.day)}'
    '_${_two(local.hour)}${_two(local.minute)}';

bool _zonesReady = false;

/// The zone named [name], or Riyadh when there is none or it is unknown:
/// what the server does with the same `timeZone`.
tz.Location zoneNamed(String? name) {
  if (!_zonesReady) {
    tzdata.initializeTimeZones();
    _zonesReady = true;
  }
  if (name != null && name.isNotEmpty) {
    try {
      return tz.getLocation(name);
    } on tz.LocationNotFoundException {
      // a bare offset such as "GMT+03:00"
    }
  }
  return tz.getLocation(defaultZone);
}

/// The phone's zone name, as the patient's app writes it to the profile;
/// null when the database does not know it.
Future<String?> phoneZoneName() async {
  final name = (await FlutterTimezone.getLocalTimezone()).identifier;
  zoneNamed(null); // the database
  try {
    tz.getLocation(name);
    return name;
  } on tz.LocationNotFoundException {
    return null;
  }
}

/// The patient's clock: for the patient, the phone's; for a caregiver, the
/// patient's profile (`timeZone`). Riyadh when there is none.
Future<tz.Location> patientZone(
    {required String patientId, required bool own, FirebaseFirestore? db}) async {
  try {
    if (own) return zoneNamed(await phoneZoneName());
    final d = await (db ?? FirebaseFirestore.instance).doc('users/$patientId').get();
    final name = d.data()?['timeZone'];
    return zoneNamed(name is String ? name : null);
  } catch (e) {
    debugPrint('[meds] zone: ${e.runtimeType}');
    return zoneNamed(null);
  }
}

enum DoseState { upcoming, due, taken, missed }

class TodayDose {
  const TodayDose({
    required this.id,
    required this.alarm,
    required this.at,
    required this.state,
    this.takenAt,
  });

  final String id;
  final MedAlarm alarm;

  /// On the patient's clock.
  final tz.TZDateTime at;
  final DoseState state;
  final DateTime? takenAt;

  /// "أخذته" is offered until the day ends.
  bool get canTake => state == DoseState.due || state == DoseState.missed;
}

/// Today's doses on [now]'s clock, in order of time. [taken] is the dose ids
/// already marked, with when. A dose before the medicine's last change does
/// not count, as on the server, unless it was marked.
List<TodayDose> todayDoses(
    Iterable<MedAlarm> alarms, Map<String, DateTime> taken, tz.TZDateTime now) {
  final today = now.weekday % 7; // 0 is Sunday, as repeatDays
  final out = <TodayDose>[];
  for (final a in alarms) {
    final time = a.time;
    if (!a.enabled || time == null || !a.repeatDays.contains(today)) continue;
    final at = tz.TZDateTime(now.location, now.year, now.month, now.day, time.hour, time.minute);
    final id = doseIdOf(a.patientId, a.medKey, at);
    final takenAt = taken[id];
    final changed = a.updatedAt;
    if (takenAt == null && changed != null && !at.isAfter(changed)) continue;
    final state = takenAt != null
        ? DoseState.taken
        : now.isBefore(at)
            ? DoseState.upcoming
            : now.difference(at) < missedAfter
                ? DoseState.due
                : DoseState.missed;
    out.add(TodayDose(id: id, alarm: a, at: at, state: state, takenAt: takenAt));
  }
  out.sort((x, y) {
    final t = x.at.compareTo(y.at);
    return t != 0 ? t : x.alarm.medKey.compareTo(y.alarm.medKey);
  });
  return out;
}

/// The last time [hour]:[minute] came on [now]'s clock, today or yesterday:
/// the dose a reminder was about when "أخذته" is pressed later.
tz.TZDateTime lastAt(tz.TZDateTime now, int hour, int minute) {
  final t = tz.TZDateTime(now.location, now.year, now.month, now.day, hour, minute);
  return t.isAfter(now)
      ? tz.TZDateTime(now.location, now.year, now.month, now.day - 1, hour, minute)
      : t;
}

class MedDoseRepository {
  MedDoseRepository({FirebaseFirestore? db})
      : _db = db ?? FirebaseFirestore.instance;

  final FirebaseFirestore _db;

  CollectionReference<Map<String, dynamic>> get _col => _db.collection('medDoses');

  /// The doses of [patientId] marked as taken from [from] to [to], by id.
  Stream<Map<String, DateTime>> taken(String patientId, DateTime from, DateTime to) => _col
      .where('patientId', isEqualTo: patientId)
      .where('scheduledAt', isGreaterThanOrEqualTo: Timestamp.fromDate(from))
      .where('scheduledAt', isLessThan: Timestamp.fromDate(to))
      .snapshots()
      .map((s) => {
            for (final d in s.docs)
              if (d.data()['takenAt'] is Timestamp)
                d.id: (d.data()['takenAt'] as Timestamp).toDate(),
          });

  /// Marks the dose at [at] (the patient's clock) as taken by [uid]. Once:
  /// false when it was already marked. Adds to the server's record of a
  /// missed dose rather than replacing it.
  Future<bool> markTaken({
    required String patientId,
    required String medKey,
    required tz.TZDateTime at,
    required String uid,
    required String role,
  }) {
    final ref = _col.doc(doseIdOf(patientId, medKey, at));
    final scheduled = Timestamp.fromDate(at.toUtc());
    return _db.runTransaction<bool>((tx) async {
      final snap = await tx.get(ref);
      final taken = {
        'takenAt': FieldValue.serverTimestamp(),
        'takenBy': uid,
        'takenByRole': role,
      };
      if (snap.exists) {
        if (snap.data()?['takenAt'] != null) return false;
        tx.update(ref, taken);
      } else {
        tx.set(ref, {
          'patientId': patientId,
          'medKey': medKey,
          'scheduledAt': scheduled,
          'expireAt': Timestamp.fromDate(at.toUtc().add(doseKeep)),
          ...taken,
        });
      }
      return true;
    }, timeout: const Duration(seconds: 15));
  }
}

/// Writes the phone's zone to the patient's profile, only when it changed.
/// Once per run; a failure is tried on the next launch.
class TimeZoneSync {
  TimeZoneSync({this.db, Future<String?> Function()? zoneName})
      : _zoneName = zoneName ?? phoneZoneName;

  static final instance = TimeZoneSync();

  /// For tests; the app uses Firestore.
  final FirebaseFirestore? db;
  final Future<String?> Function() _zoneName;
  String? _done;

  Future<void> start(String uid) async {
    if (_done == uid) return;
    _done = uid;
    try {
      final name = await _zoneName();
      if (name == null || name.isEmpty || name.length > 64) return;
      final ref = (db ?? FirebaseFirestore.instance).doc('users/$uid');
      if ((await ref.get()).data()?['timeZone'] == name) return;
      await ref.update({'timeZone': name});
    } catch (e) {
      _done = null;
      debugPrint('[meds] time zone: ${e.runtimeType}');
    }
  }
}

/// A medicine reminder's payload: whose, which medicine, and its time.
String medPayload({required String patientId, required String medKey, required int hour, required int minute}) =>
    jsonEncode({'type': 'med', 'patientId': patientId, 'medKey': medKey, 'time': '${_two(hour)}:${_two(minute)}'});

typedef MedPayload = ({String patientId, String medKey, int hour, int minute});

MedPayload? medPayloadOf(String payload) {
  try {
    final v = jsonDecode(payload);
    if (v is! Map || v['type'] != 'med') return null;
    final p = v['patientId'], k = v['medKey'], t = v['time'];
    final m = t is String ? RegExp(r'^(\d{2}):(\d{2})$').firstMatch(t) : null;
    if (p is! String || p.isEmpty || k is! String || k.isEmpty || m == null) return null;
    final hour = int.parse(m[1]!), minute = int.parse(m[2]!);
    if (hour > 23 || minute > 59) return null;
    return (patientId: p, medKey: k, hour: hour, minute: minute);
  } on FormatException {
    return null;
  }
}

/// The "أخذته" / "Taken" action of a reminder.
const medTakenAction = 'med_taken';

/// A patient whose medicines are asked to open: a caregiver's push of a
/// missed dose (alert_push.dart). Read by CaregiverMedsOpener.
final medsToOpen = ValueNotifier<String?>(null);

void openMeds(String patientId) {
  medsToOpen.value = null; // the same patient twice opens twice
  medsToOpen.value = patientId;
}
