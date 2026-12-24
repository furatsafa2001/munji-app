import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'link_service.dart';

/// One SOS. The id is made here, once, and every retry carries the same one,
/// so the server can tell a retry from a second alert.
class SosAlert {
  const SosAlert({
    required this.eventId,
    required this.patientId,
    required this.detectedAt,
  });

  factory SosAlert.create(String patientId) {
    final r = Random.secure();
    return SosAlert(
      eventId: [
        for (var i = 0; i < 16; i++)
          r.nextInt(256).toRadixString(16).padLeft(2, '0'),
      ].join(),
      patientId: patientId,
      detectedAt: DateTime.now(),
    );
  }

  final String eventId;

  /// Whose alert it is. Kept on the phone only: the server takes the patient
  /// from the sign-in.
  final String patientId;
  final DateTime detectedAt;

  /// What `alert_raise` receives. The time is milliseconds since the epoch,
  /// as in the other callables.
  Map<String, Object> toRequest() => {
        'eventId': eventId,
        'kind': 'sos',
        'tier': 'emergent',
        'caregiver': 'now',
        'source': 'sos',
        'detectedAt': detectedAt.millisecondsSinceEpoch,
      };

  Map<String, Object> toJson() => {
        'eventId': eventId,
        'patientId': patientId,
        'detectedAt': detectedAt.millisecondsSinceEpoch,
      };

  static SosAlert? fromJson(Object? j) => switch (j) {
        {
          'eventId': final String id,
          'patientId': final String patient,
          'detectedAt': final int at,
        } =>
          SosAlert(
            eventId: id,
            patientId: patient,
            detectedAt: DateTime.fromMillisecondsSinceEpoch(at),
          ),
        _ => null,
      };
}

/// [expired]: it did not reach the server in time and never will.
enum SosSendState { sending, sent, failed, expired }

/// How long an alert that is not through is still sent, from [SosAlert.detectedAt].
/// Later than this, caregivers would take an old emergency for one happening
/// now, so the patient is told instead.
const sosAlertLifetime = Duration(hours: 1);

/// What the screens know about sending an SOS: save it, send it, say how it
/// is going. When the outbox is ready, a class that hands the alert to it
/// implements this, and [instance] is the one line that changes.
abstract interface class SosAlerts {
  static SosAlerts instance = PhoneSosAlerts();

  /// The signed-in patient, or null.
  String? get patientId;

  /// For a signed-in patient; continues what an earlier run left unsent.
  /// Safe to call on every rebuild.
  void start(String patientId);

  /// Signed out. What is unsent stays saved for that patient.
  void stop();

  /// Saves a new alert and starts sending it. Completes when it is saved,
  /// without waiting for the server.
  Future<SosAlert> raise();

  ValueListenable<SosSendState> stateOf(String eventId);

  /// The newest alert the server does not have, or null. An expired one
  /// stays here until [dismiss].
  ValueListenable<SosAlert?> get unsent;

  /// The patient has seen that this alert expired: forget it. Does nothing
  /// to an alert that is still being sent.
  Future<void> dismiss(String eventId);
}

/// The alerts not sent yet, on the phone.
abstract class SosStore {
  Future<List<SosAlert>> load();
  Future<void> add(SosAlert a);
  Future<void> remove(String eventId);
}

class PrefsSosStore implements SosStore {
  static const _key = 'sos_unsent';
  late final _prefs = SharedPreferencesAsync();

  // One change at a time: each one reads the list and writes it back.
  Future<void> _queue = Future.value();

  @override
  Future<List<SosAlert>> load() async {
    final raw = await _prefs.getString(_key);
    if (raw == null) return [];
    try {
      return [
        for (final j in jsonDecode(raw) as List) ?SosAlert.fromJson(j),
      ];
    } catch (e) {
      // Unreadable must not stop the next alert from being saved.
      debugPrint('[sos] saved alerts unreadable: $e');
      return [];
    }
  }

  @override
  Future<void> add(SosAlert a) => _change((list) => [...list, a]);

  @override
  Future<void> remove(String eventId) =>
      _change((list) => [...list.where((a) => a.eventId != eventId)]);

  Future<void> _change(List<SosAlert> Function(List<SosAlert>) f) {
    final done = _queue.then((_) async =>
        _prefs.setString(_key, jsonEncode(f(await load()))));
    _queue = done.catchError((_) {});
    return done;
  }
}

typedef SosSend = Future<void> Function(Map<String, Object> request);

Future<void> _callAlertRaise(Map<String, Object> request) =>
    FirebaseFunctions.instanceFor(region: LinkService.region)
        .httpsCallable('alert_raise')
        .call<Object?>(request);

class _Job {
  _Job(this.alert);
  final SosAlert alert;
  final state = ValueNotifier(SosSendState.sending);
  int failures = 0;
  bool inFlight = false;

  /// The app came back during an attempt: if it fails, try again at once.
  bool again = false;
  Timer? retry;
}

/// [SosAlerts] on this phone alone: saved first, then sent with
/// `alert_raise` until the server has it or [sosAlertLifetime] is over. Each alert is sent on its own, so
/// a new one never waits for an old one.
class PhoneSosAlerts with WidgetsBindingObserver implements SosAlerts {
  PhoneSosAlerts({SosStore? store, SosSend? send, DateTime Function()? now})
      : _store = store ?? PrefsSosStore(),
        _send = send ?? _callAlertRaise,
        _now = now ?? DateTime.now;

  static const retryAfter = [
    Duration(seconds: 5),
    Duration(seconds: 10),
    Duration(seconds: 30),
    Duration(minutes: 1),
  ];
  static const _attemptLimit = Duration(seconds: 15);

  /// Saving takes milliseconds. If the phone cannot do it, the ambulance
  /// call does not wait longer than this.
  static const _saveLimit = Duration(seconds: 1);

  final SosStore _store;
  final SosSend _send;
  final DateTime Function() _now;
  final _jobs = <String, _Job>{};
  String? _patientId;

  @override
  String? get patientId => _patientId;

  @override
  final ValueNotifier<SosAlert?> unsent = ValueNotifier(null);

  @override
  ValueListenable<SosSendState> stateOf(String eventId) =>
      _jobs[eventId]?.state ?? ValueNotifier(SosSendState.sending);

  @override
  void start(String patientId) {
    if (_patientId == patientId) return;
    if (_patientId != null) stop();
    _patientId = patientId;
    WidgetsBinding.instance.addObserver(this);
    _resumeSaved(patientId);
  }

  @override
  void stop() {
    if (_patientId == null) return;
    _patientId = null;
    WidgetsBinding.instance.removeObserver(this);
    for (final j in _jobs.values) {
      j.retry?.cancel();
    }
    _jobs.clear();
    _showUnsent();
  }

  /// Back in the app, also from the call screen: iOS may have cut the
  /// request off while the app was in the background.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final id = _patientId;
    if (state != AppLifecycleState.resumed || id == null) return;
    for (final j in [..._jobs.values]) {
      j.again = j.inFlight;
      _attempt(j);
    }
    _resumeSaved(id);
  }

  Future<void> _resumeSaved(String patientId) async {
    try {
      final saved = await _store.load();
      if (_patientId != patientId) return;
      for (final a in saved) {
        if (a.patientId != patientId || _jobs.containsKey(a.eventId)) continue;
        _attempt(_jobs[a.eventId] = _Job(a));
      }
      _showUnsent();
    } catch (e) {
      debugPrint('[sos] load: $e'); // the next resume tries again
    }
  }

  @override
  Future<SosAlert> raise() async {
    final id = _patientId;
    if (id == null) throw StateError('no patient signed in');
    final alert = SosAlert.create(id);
    final job = _jobs[alert.eventId] = _Job(alert);
    try {
      await _store.add(alert).timeout(_saveLimit);
    } catch (e) {
      debugPrint('[sos] save: $e'); // still worth sending
    }
    _showUnsent();
    _attempt(job);
    return alert;
  }

  @override
  Future<void> dismiss(String eventId) async {
    if (_jobs[eventId]?.state.value != SosSendState.expired) return;
    _jobs.remove(eventId);
    _showUnsent();
    try {
      await _store.remove(eventId);
    } catch (e) {
      debugPrint('[sos] remove: $e'); // shown again at the next opening
    }
  }

  /// What is left of the alert's hour. A clock moved back by more than that
  /// makes the age unknown, which counts as over.
  Duration _left(SosAlert a) {
    final age = _now().difference(a.detectedAt);
    return age.abs() >= sosAlertLifetime ? Duration.zero : sosAlertLifetime - age;
  }

  bool _active(_Job j) => identical(_jobs[j.alert.eventId], j);

  Future<void> _attempt(_Job j) async {
    if (!_active(j) ||
        j.inFlight ||
        j.state.value == SosSendState.sent ||
        j.state.value == SosSendState.expired) {
      return;
    }
    j.retry?.cancel();
    if (_left(j.alert) == Duration.zero) {
      j.state.value = SosSendState.expired;
      return;
    }
    j.inFlight = true;
    var ok = false;
    try {
      await _send(j.alert.toRequest()).timeout(_attemptLimit);
      ok = true;
    } catch (e) {
      debugPrint('[sos] send: $e');
    }
    j.inFlight = false;

    if (ok) {
      j.state.value = SosSendState.sent;
      _showUnsent();
      try {
        await _store.remove(j.alert.eventId);
      } catch (e) {
        // Sent again at the next opening, with the same id.
        debugPrint('[sos] remove: $e');
      }
      return;
    }

    if (!_active(j)) return; // signed out meanwhile
    j.state.value = SosSendState.failed;
    final wait = j.again
        ? Duration.zero
        : retryAfter[min(j.failures, retryAfter.length - 1)];
    j.again = false;
    j.failures++;
    final left = _left(j.alert);
    j.retry = Timer(wait < left ? wait : left, () => _attempt(j));
  }

  void _showUnsent() {
    SosAlert? newest;
    for (final j in _jobs.values) {
      if (j.state.value == SosSendState.sent) continue;
      if (newest == null || j.alert.detectedAt.isAfter(newest.detectedAt)) {
        newest = j.alert;
      }
    }
    unsent.value = newest;
  }
}

/// A caregiver took the alert: `ack` {by, byName, at} on the event.
class SosAck {
  const SosAck(this.name, {this.at});

  /// Empty when the server sent no name.
  final String name;

  /// When it was taken, if the server says.
  final DateTime? at;
}

/// What the server says about an alert, for the screen after an SOS.
class SosWatch {
  SosWatch({FirebaseFirestore? db}) : _db = db ?? FirebaseFirestore.instance;
  final FirebaseFirestore _db;

  DocumentReference<Map<String, dynamic>> _user(String id) =>
      _db.collection('users').doc(id);

  /// Null until someone takes it.
  Stream<SosAck?> ack(SosAlert a) => _user(a.patientId)
      .collection('events')
      .doc(a.eventId)
      .snapshots()
      .map((d) => switch (d.data()?['ack']) {
            final Map ack => SosAck(
                switch (ack['byName']) { final String n => n.trim(), _ => '' },
                at: switch (ack['at']) {
                  final Timestamp t => t.toDate(),
                  _ => null,
                }),
            _ => null,
          });

  /// Null while not known. Read from the patient's own document, which the
  /// app has already loaded, so it also answers without a connection.
  Stream<bool?> hasCaregiver(String patientId) =>
      _user(patientId).snapshots().map((d) {
        final data = d.data();
        if (data == null) return null;
        final p = data['patient'];
        final ids = p is Map ? p['caregiverIds'] : null;
        return ids is List && ids.isNotEmpty;
      });
}
