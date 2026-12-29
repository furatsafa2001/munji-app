import 'package:cloud_firestore/cloud_firestore.dart';

/// Medicines and their reminder times: `medAlarms/{patientId}_{medKey}`.
///
/// The patient and a linked caregiver share the same documents. The id is
/// made from the medicine's name, so the same medicine typed twice lands on
/// the same document instead of producing two reminders for one dose. The
/// field names are those of `munji-backend2/src/alarms.js`.

/// The medicine's name as a stable key.
///
/// Must give exactly what `medKey` in `munji-backend2/src/alarms.js` gives:
/// a one-letter difference and the same medicine gets two documents. Change
/// both or neither.
String medKey(String medName) => medName
    .trim()
    .toLowerCase()
    .replaceAll(RegExp('[أإآ]'), 'ا')
    .replaceAll('ة', 'ه')
    .replaceAll('ى', 'ي')
    .replaceAll(RegExp(r'[\u064B-\u0652]'), '') // Arabic diacritics
    .replaceAll(RegExp(r'[^a-z0-9\u0600-\u06FF]'), '');

class MedAlarm {
  const MedAlarm({
    required this.id,
    required this.patientId,
    required this.medKey,
    required this.medName,
    required this.dose,
    required this.timeLocal,
    required this.repeatDays,
    required this.enabled,
    this.updatedAt,
  });

  final String id;
  final String patientId;
  final String medKey;
  final String medName;
  final String dose;

  /// `HH:mm`, the patient's wall clock.
  final String timeLocal;

  /// 0 to 6, 0 is Sunday (JavaScript's `getDay`), sorted, no repeats.
  final List<int> repeatDays;
  final bool enabled;

  /// The last change, by anyone. A dose before it does not count as missed
  /// (as on the server, medTime.js). Null until the server has set it.
  final DateTime? updatedAt;

  static const allDays = [0, 1, 2, 3, 4, 5, 6];

  bool get everyDay => repeatDays.length == 7;

  /// Null when [timeLocal] is not a real time. The rules' pattern lets
  /// "29:00" through, so it is checked here.
  ({int hour, int minute})? get time {
    final m = RegExp(r'^(\d{2}):(\d{2})$').firstMatch(timeLocal);
    if (m == null) return null;
    final hour = int.parse(m.group(1)!), minute = int.parse(m.group(2)!);
    return hour < 24 && minute < 60 ? (hour: hour, minute: minute) : null;
  }

  /// Tolerant: one odd document must not hide the other medicines.
  factory MedAlarm.fromMap(String id, Map<String, dynamic> d) {
    String text(String k) => d[k] is String ? d[k] as String : '';
    final raw = d['repeatDays'];
    final days = <int>{
      if (raw is List)
        for (final v in raw)
          if (v is num && v >= 0 && v <= 6) v.toInt(),
    }.toList()
      ..sort();
    return MedAlarm(
      id: id,
      patientId: text('patientId'),
      medKey: text('medKey'),
      medName: text('medName'),
      dose: text('dose'),
      timeLocal: text('timeLocal'),
      repeatDays: days,
      enabled: d['enabled'] == true,
      updatedAt: d['updatedAt'] is Timestamp
          ? (d['updatedAt'] as Timestamp).toDate()
          : null,
    );
  }
}

/// What the add form asks for.
class MedDraft {
  const MedDraft({
    required this.medName,
    required this.dose,
    required this.timeLocal,
    required this.repeatDays,
  });

  final String medName;
  final String dose;
  final String timeLocal;
  final List<int> repeatDays;
}

sealed class AddMedResult {
  const AddMedResult(this.alarm);
  final MedAlarm alarm;
}

class MedAdded extends AddMedResult {
  const MedAdded(super.alarm);
}

/// The medicine is already there; [alarm] is the existing one, untouched.
class MedDuplicate extends AddMedResult {
  const MedDuplicate(super.alarm);
}

class MedAlarmRepository {
  MedAlarmRepository({FirebaseFirestore? db})
      : _db = db ?? FirebaseFirestore.instance;

  final FirebaseFirestore _db;

  /// The same database, for the dose records of these medicines.
  FirebaseFirestore get db => _db;

  CollectionReference<Map<String, dynamic>> get _col =>
      _db.collection('medAlarms');

  Query<Map<String, dynamic>> _of(String patientId) =>
      _col.where('patientId', isEqualTo: patientId);

  static List<MedAlarm> _parse(QuerySnapshot<Map<String, dynamic>> s) =>
      [for (final d in s.docs) MedAlarm.fromMap(d.id, d.data())]
        ..sort((a, b) {
          final t = a.timeLocal.compareTo(b.timeLocal);
          return t != 0 ? t : a.medKey.compareTo(b.medKey);
        });

  /// The patient's medicines, by time.
  Stream<List<MedAlarm>> watch(String patientId) =>
      _of(patientId).snapshots().map(_parse);

  /// As [watch], and whether the answer came only from the phone's cache:
  /// an empty cache does not mean the patient has no medicines.
  Stream<({List<MedAlarm> alarms, bool fromCache})> watchWithSource(
          String patientId) =>
      _of(patientId).snapshots(includeMetadataChanges: true).map(
          (s) => (alarms: _parse(s), fromCache: s.metadata.isFromCache));

  /// Adds a medicine, or returns the one already there.
  ///
  /// A transaction, not a plain `set`: the rules let the person who created
  /// a document write it again, so a `set` would silently replace their own
  /// earlier reminder. Needs a connection.
  Future<AddMedResult> add({
    required String patientId,
    required String uid,
    required String role,
    required MedDraft draft,
  }) {
    final key = medKey(draft.medName);
    if (key.isEmpty) {
      throw ArgumentError.value(draft.medName, 'medName', 'no letters or digits');
    }
    final ref = _col.doc('${patientId}_$key');
    return _db.runTransaction<AddMedResult>((tx) async {
      final snap = await tx.get(ref);
      if (snap.exists) {
        return MedDuplicate(MedAlarm.fromMap(ref.id, snap.data()!));
      }
      final data = <String, dynamic>{
        'patientId': patientId,
        'medKey': key,
        'medName': draft.medName.trim(),
        'dose': draft.dose.trim(),
        'timeLocal': draft.timeLocal,
        'repeatDays': draft.repeatDays,
        'enabled': true,
        'createdBy': uid,
        'createdByRole': role,
        'updatedAt': FieldValue.serverTimestamp(),
        'updatedBy': uid,
      };
      tx.set(ref, data);
      return MedAdded(MedAlarm.fromMap(ref.id, data));
    }, timeout: const Duration(seconds: 15));
  }

  /// Changes everything but `patientId`, `medKey` and `createdBy`, which the
  /// rules lock. The name may change only in spelling (same [medKey]).
  Future<void> edit(MedAlarm alarm, {required String uid, required MedDraft draft}) {
    if (medKey(draft.medName) != alarm.medKey) {
      throw ArgumentError.value(draft.medName, 'medName', 'a different medicine');
    }
    return _update(alarm.id, uid, {
      'medName': draft.medName.trim(),
      'dose': draft.dose.trim(),
      'timeLocal': draft.timeLocal,
      'repeatDays': draft.repeatDays,
    });
  }

  Future<void> setEnabled(MedAlarm alarm, {required String uid, required bool enabled}) =>
      _update(alarm.id, uid, {'enabled': enabled});

  Future<void> _update(String id, String uid, Map<String, dynamic> changes) =>
      _col.doc(id).update({
        ...changes,
        'updatedAt': FieldValue.serverTimestamp(),
        'updatedBy': uid,
      });

  Future<void> delete(MedAlarm alarm) => _col.doc(alarm.id).delete();
}
