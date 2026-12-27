import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_storage/firebase_storage.dart';

import 'ecg_capture.dart';
import 'report_data.dart';

/// One saved recording (a manual 30 s one, or an alert or example strip),
/// as `onRecordingUploaded` wrote it.
class Recording {
  const Recording({
    required this.id,
    required this.startedAt,
    required this.durationSec,
    required this.storagePath,
    required this.avgHr,
    this.rmssd,
    required this.saved,
    required this.kind,
    required this.deviceSerial,
    this.eventId,
    this.sessionId,
    this.exampleKind,
    this.resultCode,
    this.resultTier,
    this.complete = true,
    this.missingSamples = 0,
  });

  factory Recording.fromDoc(String id, Map<String, dynamic> d) => Recording(
        id: id,
        startedAt: (d['startedAt'] as Timestamp).toDate(),
        durationSec: (d['durationSec'] as num?)?.toInt() ?? 30,
        storagePath: d['storagePath'] as String,
        avgHr: (d['avgHr'] as num?)?.toDouble(),
        rmssd: (d['rmssd'] as num?)?.toDouble(),
        saved: d['saved'] == true,
        kind: (d['kind'] as String?) ?? 'manual',
        deviceSerial: d['deviceSerial'] as String?,
        eventId: d['eventId'] as String?,
        sessionId: d['sessionId'] as String?,
        exampleKind: d['exampleKind'] as String?,
        resultCode: d['resultCode'] as String?,
        resultTier: d['resultTier'] as String?,
        complete: d['complete'] != false,
        missingSamples: (d['missingSamples'] as num?)?.toInt() ?? 0,
      );

  final String id;
  final DateTime startedAt;
  final int durationSec;
  final String storagePath;
  final double? avgHr;

  /// HRV (RMSSD, ms) over this recording. Null for recordings made before
  /// it was captured, or with too few beats.
  final double? rmssd;

  /// Kept past the 90-day retention.
  final bool saved;

  /// 'manual' (the patient pressed record), 'event' (the ECG around an
  /// alert) or 'example' (the ECG of one kind of ectopy the AI found in a
  /// wear, for the doctor's report).
  final String kind;
  final String? deviceSerial;

  /// An alert strip's alert (users/{uid}/events/{eventId}).
  final String? eventId;

  /// An example strip's wear, and what it is an example of ('PVC', ...).
  final String? sessionId;
  final String? exampleKind;

  /// An alert strip's alert kind ('VF/VT', ...) and tier, as the server
  /// wrote them from the upload's metadata. Null when it had none.
  final String? resultCode;
  final String? resultTier;

  /// A strip's: false when the wear ended inside its window. True for a
  /// manual recording.
  final bool complete;

  /// A strip's samples with no signal. 0 for a manual recording.
  final int missingSamples;
}

/// Reads and manages the patient's recordings.
///
/// Rules allow the patient to change only `saved`. Deleting goes through
/// the file: the patient deletes the .ecg and `onRecordingDeleted` removes
/// the document, so a record never outlives its data.
class HistoryRepository {
  HistoryRepository({FirebaseFirestore? db, FirebaseStorage? storage, FirebaseAuth? auth})
      : _db = db ?? FirebaseFirestore.instance,
        _storageOrNull = storage,
        _authOrNull = auth;

  final FirebaseFirestore _db;

  // Looked up when first used, so a test can read documents with a fake
  // Firestore alone.
  final FirebaseStorage? _storageOrNull;
  final FirebaseAuth? _authOrNull;
  FirebaseStorage get _storage => _storageOrNull ?? FirebaseStorage.instance;
  FirebaseAuth get _auth => _authOrNull ?? FirebaseAuth.instance;

  /// A manual recording is 15 KB and a strip at most 45 KB; anything near
  /// this cap is not one of ours.
  static const _maxBytes = 64 * 1024;

  String get _uid => _auth.currentUser!.uid;

  CollectionReference<Map<String, dynamic>> _col(String uid) =>
      _db.collection('users').doc(uid).collection('recordings');

  /// Newest first, within [period]: manual recordings and alert strips.
  /// Example strips belong to the doctor's report, not to the history.
  Stream<List<Recording>> watch(ReportPeriod period, {String? uid}) => _col(uid ?? _uid)
      .where('startedAt', isGreaterThanOrEqualTo: Timestamp.fromDate(period.startInstant))
      .where('startedAt', isLessThan: Timestamp.fromDate(period.endInstant))
      .orderBy('startedAt', descending: true)
      .snapshots()
      .map((s) => withoutExamples(s.docs.map((d) => Recording.fromDoc(d.id, d.data()))));

  /// Every recording but the example strips, in the same order.
  static List<Recording> withoutExamples(Iterable<Recording> list) =>
      [for (final r in list) if (r.kind != 'example') r];

  /// How many of the newest recordings [latestManual] looks through for its
  /// manual ones. Filtered here rather than in the query, which would need
  /// a new index on the server.
  static const manualLookBack = 50;

  /// The latest [limit] manual recordings, for the Monitor tab (the capture
  /// screen): no alert or example strips. Looks at the newest
  /// [manualLookBack] recordings of any kind.
  Stream<List<Recording>> latestManual({int limit = 3, String? uid}) =>
      latest(limit: manualLookBack, uid: uid)
          .map((l) => [for (final r in l) if (r.kind == 'manual') r].take(limit).toList());

  /// A linked patient's latest 10 recordings, for the caregiver's patient
  /// screen ("last recording", and the HRV of the newest manual one):
  /// manual recordings and alert strips, as in the history, no example
  /// strips. Looks at the newest [manualLookBack] recordings of any kind,
  /// so a run of example strips does not leave it empty.
  Stream<List<Recording>> latestForCaregiver(String patientId) =>
      latest(limit: manualLookBack, uid: patientId)
          .map((l) => withoutExamples(l).take(10).toList());

  /// One recording by its id, or null when there is none (an alert's
  /// strip, opened from the alert).
  Future<Recording?> one(String id, {String? uid}) async {
    final d = await _col(uid ?? _uid).doc(id).get();
    final data = d.data();
    return data == null ? null : Recording.fromDoc(d.id, data);
  }

  /// The latest few, for the Monitor tab, or for a linked patient when
  /// [uid] is given (the rules let a linked caregiver read them).
  Stream<List<Recording>> latest({int limit = 3, String? uid}) => _col(uid ?? _uid)
      .orderBy('startedAt', descending: true)
      .limit(limit)
      .snapshots()
      .map((s) => s.docs.map((d) => Recording.fromDoc(d.id, d.data())).toList());

  /// The latest manual recording that has an HRV value, or null. This is
  /// the HRV the home screens show: measured at rest during a guided
  /// recording, never the continuous reading. Looks at the last few
  /// recordings, since one with too few clean beats has no value.
  Stream<Recording?> latestHrv({String? uid}) =>
      latest(limit: 10, uid: uid).map(latestWithHrv);

  /// First recording, newest first, that is manual and has an HRV value.
  static Recording? latestWithHrv(List<Recording> newestFirst) {
    for (final r in newestFirst) {
      if (r.kind == 'manual' && r.rmssd != null) return r;
    }
    return null;
  }

  Future<EcgRecordingData> load(Recording r) async {
    final bytes = await _storage.ref(r.storagePath).getData(_maxBytes);
    final data = bytes == null ? null : EcgRecordingData.parse(bytes);
    if (data == null) throw const FormatException('not a recording');
    return data;
  }

  Future<void> setSaved(Recording r, bool saved) =>
      _col(_uid).doc(r.id).update({'saved': saved});

  Future<void> delete(Recording r) => _storage.ref(r.storagePath).delete();
}
