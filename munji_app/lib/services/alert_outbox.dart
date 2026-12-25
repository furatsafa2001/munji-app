import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:cloud_functions/cloud_functions.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../ai/ai_session.dart';
import '../ai/decision_layer.dart' show Alert;
import '../l10n/alert_strings.dart';
import 'ai_service.dart' show AiReceived;
import 'alert_service.dart';
import 'device_service.dart' show MunjiDevice;
import 'link_service.dart';
import 'sos_service.dart'
    show PhoneSosAlerts, SosSendState, sosAlertLifetime;
import 'report_uploader.dart' show ReportSink, ReportUploader;
import 'strip_uploader.dart' show StripSink, StripUploader;

// The outbox (task 10): the one listener of MunjiDevice.aiOutputs. Every
// alert of the AI is saved on the phone first, shown to the patient, then
// sent to the server with `alert_raise` until the server has it or its hour
// is over, as an SOS is (sos_service.dart). ECG strips and reports are kept
// in files; an alert's strip and an example strip are uploaded by
// StripUploader (strip_uploader.dart), told each time one is saved. The
// AI's report of a wear is one file per wear, replaced by each newer one,
// and uploaded by ReportUploader (report_uploader.dart), told the same way
// (task R3).
//
// A wear is one AI session: at each AiSessionStart the outbox makes its
// sessionId, and every strip and report after it, up to the next
// AiSessionStart, carries it in its file.
//
// Logs carry the alert's id, its kind and its state only: never a heart
// rate, the evidence or a report.

/// A new alert id: 32 hex characters, made once on the phone, as
/// SosAlert.create makes one. The server tells a retry from a second alert
/// by it.
String newOutboxId() {
  final r = Random.secure();
  return [
    for (var i = 0; i < 16; i++) r.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ].join();
}

/// The kinds whose heart rate is the finding's value (bpm). A pause's or an
/// asystole's value is in seconds, so it is not a heart rate.
const _hrFromValue = {
  'sustained_bradycardia',
  'sustained_tachycardia',
  'profound_bradycardia',
};

/// The kinds whose evidence has the heart rate as `bpm`.
const _hrFromBpm = {'VF/VT', 'VF', 'VT', 'WCT', 'fast_narrow'};

/// One alert of the AI, as the outbox keeps and sends it.
class OutboxAlert {
  const OutboxAlert({
    required this.eventId,
    required this.patientId,
    required this.kind,
    required this.tier,
    required this.caregiver,
    required this.detectedAt,
    required this.raise,
    this.hrAtEvent,
  });

  /// [wall]: the wall time AiReceived gives the alert.
  factory OutboxAlert.fromAi(Alert a, DateTime wall, String patientId,
      {String? eventId}) {
    final tier = tierOf(a);
    return OutboxAlert(
      eventId: eventId ?? newOutboxId(),
      patientId: patientId,
      kind: a.kind,
      tier: tier,
      // An emergent alert never waits for the patient's answer.
      caregiver: tier != AlertTier.emergent &&
              a.evidence['caregiver'] == 'ask_patient_first'
          ? 'ask_patient_first'
          : 'now',
      detectedAt: wall,
      // A notice the decision layer meant for the patient alone stays on
      // the phone.
      raise: a.evidence['audience'] != 'patient',
      hrAtEvent: _hrOf(a),
    );
  }

  final String eventId;

  /// Whose alert it is. Kept on the phone only: the server takes the patient
  /// from the sign-in.
  final String patientId;
  final String kind;
  final AlertTier tier;

  /// `now` or `ask_patient_first`: the decision layer's route.
  final String caregiver;
  final DateTime detectedAt;

  /// Sent to the server with `alert_raise`.
  final bool raise;
  final double? hrAtEvent;

  /// The tier of [alertKinds]; for a kind this app does not know, by the
  /// alert's severity.
  static AlertTier tierOf(Alert a) =>
      alertKinds[a.kind]?.tier ??
      switch (a.severity) {
        'critical' => AlertTier.emergent,
        'warning' => AlertTier.urgent,
        _ => AlertTier.tech,
      };

  static double? _hrOf(Alert a) {
    final v = _hrFromValue.contains(a.kind)
        ? a.evidence['value']
        : _hrFromBpm.contains(a.kind)
            ? a.evidence['bpm']
            : null;
    return v is num && v.isFinite ? v.toDouble() : null;
  }

  PatientAlert get patientAlert => PatientAlert(
        eventId: eventId,
        patientId: patientId,
        kind: kind,
        tier: tier,
        detectedAt: detectedAt,
      );

  /// What `alert_raise` receives: SosAlert.toRequest's fields and the
  /// contract's. The time is milliseconds since the epoch.
  Map<String, Object> toRequest({String modelVersion = aiModelVersion}) => {
        'eventId': eventId,
        'kind': kind,
        'tier': tier.name,
        'caregiver': caregiver,
        'source': 'ai',
        'detectedAt': detectedAt.millisecondsSinceEpoch,
        'modelVersion': modelVersion,
        'hrAtEvent': ?hrAtEvent,
      };

  Map<String, Object> toJson() => {
        'eventId': eventId,
        'patientId': patientId,
        'kind': kind,
        'tier': tier.name,
        'caregiver': caregiver,
        'detectedAt': detectedAt.millisecondsSinceEpoch,
        'raise': raise,
        'hrAtEvent': ?hrAtEvent,
      };

  static OutboxAlert? fromJson(Object? j) => switch (j) {
        {
          'eventId': final String id,
          'patientId': final String patient,
          'kind': final String kind,
          'tier': final String tier,
          'caregiver': final String caregiver,
          'detectedAt': final int at,
          'raise': final bool raise,
        } =>
          OutboxAlert(
            eventId: id,
            patientId: patient,
            kind: kind,
            tier: AlertTier.parse(tier) ?? AlertTier.urgent,
            caregiver: caregiver,
            detectedAt: DateTime.fromMillisecondsSinceEpoch(at),
            raise: raise,
            hrAtEvent: switch (j['hrAtEvent']) {
              final num v => v.toDouble(),
              _ => null,
            },
          ),
        _ => null,
      };
}

// ------------------------------------------------------------------ stores

/// The alerts not sent yet, on the phone.
abstract class OutboxStore {
  Future<List<OutboxAlert>> load(String patientId);
  Future<void> add(OutboxAlert a);
  Future<void> remove(String patientId, String eventId);
}

/// As PrefsSosStore: one list per patient, one change at a time.
class PrefsOutboxStore implements OutboxStore {
  late final _prefs = SharedPreferencesAsync();
  Future<void> _queue = Future.value();

  static String keyOf(String patientId) => 'alert_outbox_$patientId';

  @override
  Future<List<OutboxAlert>> load(String patientId) async {
    final raw = await _prefs.getString(keyOf(patientId));
    if (raw == null) return [];
    try {
      return [for (final j in jsonDecode(raw) as List) ?OutboxAlert.fromJson(j)];
    } catch (e) {
      // Unreadable must not stop the next alert from being saved.
      debugPrint('[outbox] saved alerts unreadable: ${e.runtimeType}');
      return [];
    }
  }

  @override
  Future<void> add(OutboxAlert a) => _change(a.patientId, (l) => [...l, a]);

  @override
  Future<void> remove(String patientId, String eventId) => _change(
      patientId, (l) => [...l.where((a) => a.eventId != eventId)]);

  Future<void> _change(
      String patientId, List<OutboxAlert> Function(List<OutboxAlert>) f) {
    final done = _queue.then((_) async => _prefs.setString(
        keyOf(patientId),
        jsonEncode([for (final a in f(await load(patientId))) a.toJson()])));
    _queue = done.catchError((_) {});
    return done;
  }
}

/// Where ECG strips and reports wait for their upload.
abstract class OutboxFiles {
  /// [eventId]: the alert the strip is the ECG of, if the outbox knows it.
  /// [sessionId]: the wear the strip is of, if there is one.
  Future<void> saveStrip(String patientId, String id, AiStripOut strip,
      DateTime wall, {String? eventId, String? sessionId});

  /// The wear's report: one file per [sessionId], replaced by each newer
  /// report of that wear.
  Future<void> saveReport(
      String patientId, String sessionId, AiReportOut report, DateTime wall);
}

/// One JSON file per strip, and one per wear's report, in
/// `munji_outbox/<patientId>/` of the app's support folder. Each is written
/// to `<name>.tmp` first and then renamed, so an app that dies while writing
/// leaves no half file under the real name.
class DirOutboxFiles implements OutboxFiles {
  DirOutboxFiles({
    Future<Directory> Function()? root,
    this.modelVersion = aiModelVersion,
  }) : _root = root ?? getApplicationSupportDirectory;
  final Future<Directory> Function() _root;

  /// Kept in each report file: what `ai_report_save` receives.
  final String modelVersion;

  /// A report file's own fields, the uploader's (report_uploader.dart):
  /// kept when a newer report of the same wear replaces the file.
  static const uploaderFields = ['lastSentAtMs', 'sentKind', 'sentAtSec'];

  /// One change at a time per file, for every DirOutboxFiles of the app:
  /// the outbox replaces a report file while the uploader may be writing
  /// what it sent into it, and neither may write over the other's newer
  /// content.
  static final _locks = <String, Future<void>>{};

  static Future<T> locked<T>(String path, Future<T> Function() f) {
    final before = _locks[path] ?? Future<void>.value();
    final done = before.then((_) => f());
    final tail = done.then<void>((_) {}, onError: (_) {});
    _locks[path] = tail;
    tail.whenComplete(() {
      if (identical(_locks[path], tail)) _locks.remove(path);
    }).ignore();
    return done;
  }

  /// `report_<sessionId>.json` of [patientId].
  Future<File> reportFileOf(String patientId, String sessionId) async =>
      File('${(await dirOf(patientId)).path}/report_$sessionId.json');

  Future<Directory> dirOf(String patientId) async {
    final d = Directory('${(await _root()).path}/munji_outbox/$patientId');
    await d.create(recursive: true);
    return d;
  }

  Future<void> _write(String patientId, String name, Map<String, Object?> j) async {
    final d = await dirOf(patientId);
    final tmp = File('${d.path}/$name.tmp');
    await tmp.writeAsString(jsonEncode(j), flush: true);
    await tmp.rename('${d.path}/$name');
  }

  @override
  Future<void> saveStrip(String patientId, String id, AiStripOut s,
      DateTime wall, {String? eventId, String? sessionId}) {
    final mv = ByteData(s.mv.length * 8);
    for (var i = 0; i < s.mv.length; i++) {
      mv.setFloat64(i * 8, s.mv[i], Endian.little);
    }
    return _write(patientId, 'strip_$id.json', {
      'id': id,
      'patientId': patientId,
      'eventId': eventId,
      'sessionId': sessionId,
      'wall': wall.millisecondsSinceEpoch,
      'request': {
        't': s.request.t,
        'start': s.request.start,
        'end': s.request.end,
        'reason': s.request.reason,
      },
      'firstSample': s.firstSample,
      'serviceT': s.serviceT,
      'complete': s.complete,
      'samples': s.mv.length,
      'mv': base64Encode(mv.buffer.asUint8List()),
      'flags': base64Encode(s.flags.buffer
          .asUint8List(s.flags.offsetInBytes, s.flags.lengthInBytes)),
      'uploaded': false,
    });
  }

  /// [wall]: AiReceived.wall of the report, AiService.wallOf(serviceT).
  ///
  /// `atSec` is the report's own time, AiReportOut.at: the timeline's now in
  /// the session's seconds (AiSession._report). `startedAtMs` is the wall
  /// of the session's first sample: wall - at. The report's serviceT is
  /// AiTimeline.tOf(now), and tOf is a line of slope 1/250 s a sample
  /// (ai_timeline.dart), so tOf(now) - now / 250 = tOf(0); wallOf adds the
  /// service's start. at x 1000 = 4 x now ms exactly, so startedAtMs +
  /// atSec x 1000 is the report's wall, to the millisecond. tOf is read from
  /// the last packet: two reports of a wear may differ in startedAtMs by the
  /// Bluetooth's jitter and the patch's clock, each exact with its own atSec.
  @override
  Future<void> saveReport(String patientId, String sessionId, AiReportOut r,
      DateTime wall) async {
    final f = await reportFileOf(patientId, sessionId);
    await locked(f.path, () async {
      final kept = <String, Object?>{};
      try {
        if (await f.exists()) {
          final old = jsonDecode(await f.readAsString());
          if (old is Map && old['sessionId'] == sessionId) {
            for (final k in uploaderFields) {
              if (old.containsKey(k)) kept[k] = old[k];
            }
          }
        }
      } catch (_) {
        // unreadable: replaced, as if there were none
      }
      await _write(patientId, 'report_$sessionId.json', {
        'sessionId': sessionId,
        'patientId': patientId,
        'kind': r.kind,
        'atSec': r.at,
        'startedAtMs': wall.millisecondsSinceEpoch - (r.at * 1000).round(),
        'wall': wall.millisecondsSinceEpoch,
        'serviceT': r.serviceT,
        'modelVersion': modelVersion,
        'json': r.json,
        'uploaded': false,
        ...kept,
      });
    });
  }
}

// ------------------------------------------------------------------ outbox

Future<Object?> _callable(String name, Map<String, Object> request) async =>
    (await FirebaseFunctions.instanceFor(region: LinkService.region)
            .httpsCallable(name)
            .call<Object?>(request))
        .data;

class _Job {
  _Job(this.alert);
  final OutboxAlert alert;
  final state = ValueNotifier(SosSendState.sending);
  int failures = 0;
  bool inFlight = false;

  /// The app came back during an attempt: if it fails, try again at once.
  bool again = false;
  Timer? retry;
}

/// [PatientAlertFeed] on this phone: saved first, shown, then sent with
/// `alert_raise` until the server has it or [sosAlertLifetime] is over.
class AlertOutbox with WidgetsBindingObserver implements PatientAlertFeed {
  AlertOutbox({
    Stream<AiReceived> Function()? outputs,
    OutboxStore? store,
    OutboxFiles? files,
    AlertCall? call,
    DateTime Function()? now,
    this._strips,
    this._reports,
    this.modelVersion = aiModelVersion,
  })  : _outputs = outputs ?? (() => MunjiDevice.aiOutputs),
        _store = store ?? PrefsOutboxStore(),
        _files = files ?? DirOutboxFiles(),
        _call = call ?? _callable,
        _now = now ?? DateTime.now;

  static AlertOutbox instance = AlertOutbox();

  static const _attemptLimit = Duration(seconds: 15);

  /// Saving takes milliseconds. If the phone cannot do it, the patient's
  /// question does not wait longer than this.
  static const _saveLimit = Duration(seconds: 1);

  /// The alert ECG windows remembered for the strips that come after them.
  static const _windowsKept = 50;

  final Stream<AiReceived> Function() _outputs;
  final OutboxStore _store;
  final OutboxFiles _files;
  final AlertCall _call;
  final DateTime Function() _now;
  final StripSink? _strips;
  final ReportSink? _reports;
  final String modelVersion;

  StreamSubscription<AiReceived>? _sub;
  final _shown = StreamController<PatientAlert>.broadcast();
  final _jobs = <String, _Job>{};
  String? _patientId;
  String? _lastPatientId;

  /// An alert's ECG request -> its id, so that the strip of that request
  /// names its alert. The key is the strip's RecordingRequest as _emit makes
  /// it: (t, reason, start, end), the reason being the alert's kind; two
  /// alerts at one moment have one window but not one kind.
  final _windows = <(double, String, double, double), String>{};

  /// The patient signed in when the last AiSessionStart came: that session's
  /// outputs are theirs, even those that come after a sign-out or the next
  /// patient's start() (the stream keeps its order).
  String? _sessionPatient;

  /// The wear of the last AiSessionStart: its sessionId, made then. Null
  /// before the first session of this run.
  String? _sessionId;

  /// The signed-in patient, or null.
  String? get patientId => _patientId;

  /// Once per run of the app, before the AI starts. A second call does
  /// nothing: the AI's outputs take one listener only.
  void listen() {
    PatientAlertFeed.instance = this;
    _sub ??= _outputs().listen(
      _onOutput,
      onError: (Object e) => debugPrint('[outbox] outputs: ${e.runtimeType}'),
    );
  }

  /// For a signed-in patient; sends what an earlier run left unsent. Safe to
  /// call on every rebuild.
  void start(String patientId) {
    if (_patientId == patientId) return;
    if (_patientId != null) stop();
    _patientId = _lastPatientId = patientId;
    WidgetsBinding.instance.addObserver(this);
    _resumeSaved(patientId);
  }

  /// Signed out. What is unsent stays saved for that patient.
  void stop() {
    if (_patientId == null) return;
    _patientId = null;
    WidgetsBinding.instance.removeObserver(this);
    for (final j in _jobs.values) {
      j.retry?.cancel();
    }
    _jobs.clear();
  }

  @override
  Stream<PatientAlert> alerts(String patientId) =>
      _shown.stream.where((a) => a.patientId == patientId);

  @override
  ValueListenable<SosSendState> stateOf(String eventId) =>
      _jobs[eventId]?.state ?? ValueNotifier(SosSendState.sending);

  /// The next attempt of this alert is waiting on its timer.
  @visibleForTesting
  bool retryPending(String eventId) =>
      _jobs[eventId]?.retry?.isActive ?? false;

  /// Back in the app: iOS may have cut a request off in the background.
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

  /// Before any session in this run: the signed-in patient, or, after a
  /// sign-out, the one before.
  String? get _owner => _patientId ?? _lastPatientId;

  Future<void> _onOutput(AiReceived r) async {
    // Read when the output comes, in the stream's order, before any await.
    if (r.output is AiSessionStart) {
      _sessionPatient = _owner;
      _sessionId = newOutboxId();
    }
    final patient = _sessionPatient ?? _owner;
    final session = _sessionId;
    switch (r.output) {
      case AiAlertOut(:final alert) || AiNoticeOut(:final alert):
        await _onAlert(alert, r.wall, patient);
      case final AiStripOut s:
        await _keep('strip', patient, (patient, id) async {
          final q = s.request;
          final eventId = _windows[(q.t, q.reason, q.start, q.end)];
          await _files.saveStrip(patient, id, s, r.wall,
              eventId: eventId, sessionId: session);
          (_strips ?? StripUploader.instance).stripSaved(patient);
        });
      case final AiReportOut rep:
        if (session == null) {
          debugPrint('[outbox] report: no session, not kept');
          return;
        }
        await _keep('report', patient, id: session, (patient, id) async {
          await _files.saveReport(patient, id, rep, r.wall);
          (_reports ?? ReportUploader.instance).reportSaved(patient);
        });
      case AiHealthOut():
        debugPrint('[outbox] health: not kept');
      case AiSessionStart(session: final n):
        debugPrint('[outbox] AI session $n started: wear $session');
        if (patient != null && session != null) {
          (_reports ?? ReportUploader.instance).sessionStarted(patient, session);
        }
      case AiSessionFailed(:final session, :final cause):
        debugPrint('[outbox] AI session $session failed ($cause): not kept');
    }
  }

  Future<void> _onAlert(Alert a, DateTime wall, String? patient) async {
    if (patient == null) {
      debugPrint('[outbox] ${a.kind}: no patient, not kept');
      return;
    }
    final alert = OutboxAlert.fromAi(a, wall, patient);
    final window = a.evidence['save_ecg'];
    if (window is Map &&
        window['start'] is double &&
        window['end'] is double) {
      _windows[(
        a.t,
        a.kind,
        window['start'] as double,
        window['end'] as double,
      )] = alert.eventId;
      while (_windows.length > _windowsKept) {
        _windows.remove(_windows.keys.first);
      }
    }
    try {
      await _store.add(alert).timeout(_saveLimit);
    } catch (e) {
      debugPrint('[outbox] ${alert.eventId} ${alert.kind} save: ${e.runtimeType}');
    }
    _shown.add(alert.patientAlert);
    debugPrint('[outbox] ${alert.eventId} ${alert.kind} saved and shown');

    if (!alert.raise) {
      // For the patient alone: nothing to send.
      try {
        await _store.remove(patient, alert.eventId);
      } catch (e) {
        debugPrint('[outbox] ${alert.eventId} remove: ${e.runtimeType}');
      }
      return;
    }
    // Signed out meanwhile: the next start of this patient sends it.
    if (_patientId != patient || _jobs.containsKey(alert.eventId)) return;
    _attempt(_jobs[alert.eventId] = _Job(alert));
  }

  /// [id]: the file's id; a new one when not given.
  Future<void> _keep(String what, String? patient,
      Future<void> Function(String patient, String id) save,
      {String? id}) async {
    if (patient == null) {
      debugPrint('[outbox] $what: no patient, not kept');
      return;
    }
    id ??= newOutboxId();
    try {
      await save(patient, id);
      debugPrint('[outbox] $what $id kept');
    } catch (e) {
      debugPrint('[outbox] $what $id: ${e.runtimeType}');
    }
  }

  Future<void> _resumeSaved(String patientId) async {
    try {
      final saved = await _store.load(patientId);
      if (_patientId != patientId) return;
      for (final a in saved) {
        if (_jobs.containsKey(a.eventId)) continue;
        if (!a.raise) {
          await _store.remove(patientId, a.eventId);
          continue;
        }
        // Not shown again: the patient was asked when it came.
        _attempt(_jobs[a.eventId] = _Job(a));
      }
    } catch (e) {
      debugPrint('[outbox] load: ${e.runtimeType}'); // the next resume tries again
    }
  }

  /// What is left of the alert's hour. A clock moved back by more than that
  /// makes the age unknown, which counts as over.
  Duration _left(OutboxAlert a) {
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
    final a = j.alert;
    if (_left(a) == Duration.zero) {
      j.state.value = SosSendState.expired;
      debugPrint('[outbox] ${a.eventId} ${a.kind} expired: not sent');
      try {
        await _store.remove(a.patientId, a.eventId);
      } catch (e) {
        debugPrint('[outbox] ${a.eventId} remove: ${e.runtimeType}');
      }
      return;
    }
    j.inFlight = true;
    var ok = false;
    try {
      await _call('alert_raise', a.toRequest(modelVersion: modelVersion))
          .timeout(_attemptLimit);
      ok = true;
    } catch (e) {
      debugPrint('[outbox] ${a.eventId} ${a.kind} send: ${e.runtimeType}');
    }
    j.inFlight = false;

    if (ok) {
      j.state.value = SosSendState.sent;
      debugPrint('[outbox] ${a.eventId} ${a.kind} sent');
      try {
        await _store.remove(a.patientId, a.eventId);
      } catch (e) {
        // Sent again at the next start, with the same id.
        debugPrint('[outbox] ${a.eventId} remove: ${e.runtimeType}');
      }
      return;
    }

    if (!_active(j)) return; // signed out meanwhile
    j.state.value = SosSendState.failed;
    const steps = PhoneSosAlerts.retryAfter;
    final wait =
        j.again ? Duration.zero : steps[min(j.failures, steps.length - 1)];
    j.again = false;
    j.failures++;
    final left = _left(a);
    j.retry = Timer(wait < left ? wait : left, () => _attempt(j));
  }
}
