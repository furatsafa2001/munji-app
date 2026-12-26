import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:flutter/foundation.dart';

import '../ai/decision_layer.dart' show askPatientFirst;
import '../l10n/alert_strings.dart';
import 'link_service.dart';
import 'sos_service.dart' show SosSendState;

// The alert document users/{patientId}/events/{eventId}: the apps only read
// it; every change goes through a Cloud Function.

/// How long the patient has to answer the symptom question. The server
/// counts the same time on its own.
const patientAnswerTime = Duration(seconds: 30);

/// The ambulance question comes this long after the alert was sent.
const ambulanceAskAfter = Duration(minutes: 1);

/// The server stops repeating an alert nobody took after this long.
const alertRepeatsFor = Duration(hours: 1);

// ------------------------------------------------------------- the patient

/// An alert of the AI, for the patient's screens.
class PatientAlert {
  const PatientAlert({
    required this.eventId,
    required this.patientId,
    required this.kind,
    required this.tier,
    required this.detectedAt,
  });

  final String eventId;
  final String patientId;
  final String kind;
  final AlertTier tier;
  final DateTime detectedAt;

  /// The patient is asked about symptoms before the caregivers are told.
  bool get asksPatient =>
      tier != AlertTier.emergent && askPatientFirst.contains(kind);
}

/// Where the patient's screens get the AI's alerts, and how sending each one
/// is going. The outbox (task 10) will implement this and be put in
/// [instance]. It is the only listener of `MunjiDevice.aiOutputs`; nothing
/// here listens to that.
abstract interface class PatientAlertFeed {
  static PatientAlertFeed instance = const NoPatientAlerts();

  /// Each alert once, when it is saved on the phone.
  Stream<PatientAlert> alerts(String patientId);

  ValueListenable<SosSendState> stateOf(String eventId);
}

/// Until the outbox exists.
class NoPatientAlerts implements PatientAlertFeed {
  const NoPatientAlerts();
  @override
  Stream<PatientAlert> alerts(String patientId) => const Stream.empty();
  @override
  ValueListenable<SosSendState> stateOf(String eventId) =>
      ValueNotifier(SosSendState.sending);
}

// ------------------------------------------------------------ the document

Map<Object?, Object?>? _map(Object? v) => v is Map ? v : null;

/// A Firestore timestamp, or the milliseconds a callable answers with.
DateTime? _time(Object? v) => switch (v) {
      final Timestamp t => t.toDate(),
      final num ms => DateTime.fromMillisecondsSinceEpoch(ms.toInt()),
      _ => null,
    };

String _text(Object? v) => v is String ? v.trim() : '';

/// `ack` {by, byName, at}: the first caregiver who took the alert.
class AlertAck {
  const AlertAck({required this.by, this.byName = '', this.at});
  static AlertAck? parse(Object? v) => switch (_map(v)) {
        final m? => AlertAck(
            by: _text(m['by']), byName: _text(m['byName']), at: _time(m['at'])),
        null => null,
      };
  final String by;
  final String byName;
  final DateTime? at;
}

/// `ambulance` {answer, by, at}. `byName` is not in the contract yet: read
/// when it is there.
class AlertAmbulance {
  const AlertAmbulance({required this.called, required this.by, this.byName = ''});
  static AlertAmbulance? parse(Object? v) => switch (_map(v)) {
        final m? when m['answer'] == 'yes' || m['answer'] == 'no' =>
          AlertAmbulance(
              called: m['answer'] == 'yes',
              by: _text(m['by']),
              byName: _text(m['byName'])),
        _ => null,
      };
  final bool called;
  final String by;
  final String byName;
}

/// One alert as the caregiver's screens need it.
class AlertEvent {
  const AlertEvent({
    required this.eventId,
    required this.patientId,
    required this.kind,
    required this.tier,
    required this.status,
    required this.createdAt,
    this.sentAt,
    this.detectedAt,
    this.closeReason,
    this.ack,
    this.ambulance,
    this.stripId,
  });

  factory AlertEvent.fromMap(
      String patientId, String eventId, Map<String, dynamic> m) {
    final kind = _text(m['kind']);
    final detectedAt = _time(m['detectedAt']);
    return AlertEvent(
      eventId: eventId,
      patientId: patientId,
      kind: kind,
      tier: AlertTier.parse(m['tier']) ??
          alertKinds[kind]?.tier ??
          AlertTier.urgent,
      status: _text(m['status']),
      createdAt: _time(m['createdAt']) ?? detectedAt ?? DateTime.now(),
      sentAt: _time(m['sentAt']),
      detectedAt: detectedAt,
      closeReason: m['closeReason'] as String?,
      ack: AlertAck.parse(m['ack']),
      ambulance: AlertAmbulance.parse(m['ambulance']),
      stripId: switch (_text(m['stripId'])) { '' => null, final id => id },
    );
  }

  final String eventId;
  final String patientId;
  final String kind;
  final AlertTier tier;
  final String status;
  final DateTime createdAt;

  /// When it went out to the caregivers: after the patient's answer, for an
  /// alert that asks first. Null on an alert from before this field.
  final DateTime? sentAt;
  final DateTime? detectedAt;
  final String? closeReason;
  final AlertAck? ack;
  final AlertAmbulance? ambulance;

  /// The recording of the ECG around the alert (users/{patient}/recordings/
  /// {stripId}), once the server has linked it. Null before, and for an
  /// alert whose kind keeps no ECG.
  final String? stripId;

  /// The same alert with what a callable just answered, before the document
  /// itself arrives.
  AlertEvent withReply(AlertReply? r) => r == null
      ? this
      : AlertEvent(
          eventId: eventId,
          patientId: patientId,
          kind: kind,
          tier: tier,
          status: status,
          createdAt: createdAt,
          sentAt: sentAt,
          detectedAt: detectedAt,
          closeReason: closeReason,
          ack: ack ?? r.ack,
          ambulance: ambulance ?? r.ambulance,
          stripId: stripId,
        );

  /// When it happened, for display. [createdAt] is when the server got it.
  DateTime get at => detectedAt ?? createdAt;

  bool get isTech => tier == AlertTier.tech;
  bool get isPatientOk => status == 'patient_ok' || closeReason == 'patient_ok';
  bool get isAsking => status == 'asking_patient';
  bool get isClosed => isTech || isPatientOk || status == 'closed';

  /// The patient is still being asked. After a minute it shows anyway: the
  /// server should have moved on by then.
  bool isHidden(DateTime now) =>
      isAsking && now.difference(createdAt) < const Duration(minutes: 1);

  /// For the list only. The contract closes an alert when the ambulance was
  /// called, so one that was taken and needed no ambulance stays `acknowledged`
  /// for good; an hour after it was taken it moves down.
  bool isOpen(DateTime now) {
    if (isClosed) return false;
    final a = ack;
    return a == null || now.difference(a.at ?? createdAt) < alertRepeatsFor;
  }

  bool nobodyAnswered(DateTime now) =>
      !isClosed && ack == null && now.difference(createdAt) >= alertRepeatsFor;

  bool asksAmbulance(DateTime now) =>
      !isClosed &&
      !isAsking &&
      ambulance == null &&
      now.difference(sentAt ?? createdAt) >= ambulanceAskAfter;
}

/// Reads the alerts of a linked patient.
abstract interface class AlertEvents {
  /// The newest 20, newest first.
  Stream<List<AlertEvent>> latest(String patientId);

  /// Null when there is no such alert.
  Stream<AlertEvent?> one(String patientId, String eventId);
}

class FirestoreAlertEvents implements AlertEvents {
  FirestoreAlertEvents({FirebaseFirestore? db})
      : _db = db ?? FirebaseFirestore.instance;
  final FirebaseFirestore _db;

  CollectionReference<Map<String, dynamic>> _events(String patientId) =>
      _db.collection('users').doc(patientId).collection('events');

  // No `where`: it would need a new index.
  @override
  Stream<List<AlertEvent>> latest(String patientId) => _events(patientId)
      .orderBy('createdAt', descending: true)
      .limit(20)
      .snapshots()
      .map((s) => [
            for (final d in s.docs) AlertEvent.fromMap(patientId, d.id, d.data())
          ]);

  @override
  Stream<AlertEvent?> one(String patientId, String eventId) =>
      _events(patientId).doc(eventId).snapshots().map((d) {
        final data = d.data();
        return data == null
            ? null
            : AlertEvent.fromMap(patientId, eventId, data);
      });
}

// ------------------------------------------------------------- the actions

enum PatientAnswer { ok, symptoms }

/// What each of the three functions answers with: the alert as it is now,
/// {status, ack, ambulance}, times in milliseconds.
class AlertReply {
  const AlertReply({this.status = '', this.closeReason, this.ack, this.ambulance});

  factory AlertReply.parse(Object? data) {
    final m = _map(data);
    return AlertReply(
      status: _text(m?['status']),
      closeReason: _text(m?['closeReason']),
      ack: AlertAck.parse(m?['ack']),
      ambulance: AlertAmbulance.parse(m?['ambulance']),
    );
  }

  final String status;
  final String? closeReason;
  final AlertAck? ack;
  final AlertAmbulance? ambulance;

  bool get isPatientOk => status == 'patient_ok' || closeReason == 'patient_ok';
}

/// The three things a person can do about an alert. Each throws when the
/// server could not be reached or refused.
abstract interface class AlertActions {
  static AlertActions instance = CallableAlertActions();

  /// `alert_patient_answer`. Too late: answers with the current state.
  Future<AlertReply> patientAnswer(String eventId, PatientAnswer answer);

  /// `alert_ack`. The first one wins; the others are told who it was.
  Future<AlertReply> ack(String patientId, String eventId);

  /// `alert_ambulance`.
  Future<AlertReply> ambulance(String patientId, String eventId,
      {required bool called});
}

typedef AlertCall = Future<Object?> Function(
    String name, Map<String, Object> request);

Future<Object?> _callable(String name, Map<String, Object> request) async =>
    (await FirebaseFunctions.instanceFor(region: LinkService.region)
            .httpsCallable(name)
            .call<Object?>(request))
        .data;

class CallableAlertActions implements AlertActions {
  CallableAlertActions({AlertCall? call}) : _call = call ?? _callable;
  final AlertCall _call;

  static const _limit = Duration(seconds: 10);

  Future<AlertReply> _send(String name, Map<String, Object> request) async =>
      AlertReply.parse(await _call(name, request).timeout(_limit));

  @override
  Future<AlertReply> patientAnswer(String eventId, PatientAnswer answer) =>
      _send('alert_patient_answer', {'eventId': eventId, 'answer': answer.name});

  @override
  Future<AlertReply> ack(String patientId, String eventId) =>
      _send('alert_ack', {'patientId': patientId, 'eventId': eventId});

  @override
  Future<AlertReply> ambulance(String patientId, String eventId,
          {required bool called}) =>
      _send('alert_ambulance', {
        'patientId': patientId,
        'eventId': eventId,
        'answer': called ? 'yes' : 'no',
      });
}

// ------------------------------------------------- opened from a notification

typedef AlertRef = ({String patientId, String eventId});

/// What [openAlert] asked for, until the caregiver's alerts screen opens it.
final alertToOpen = ValueNotifier<AlertRef?>(null);

/// Opens one alert on a caregiver's phone, for the push of task 10. Works
/// before the app has finished starting: the alert opens once the
/// caregiver's screens are up.
void openAlert(String patientId, String eventId) =>
    alertToOpen.value = (patientId: patientId, eventId: eventId);
