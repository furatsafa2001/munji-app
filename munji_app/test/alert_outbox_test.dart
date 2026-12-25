import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/ai/ai_session.dart';
import 'package:munji_app/ai/decision_layer.dart' show Alert, RecordingRequest;
import 'package:munji_app/l10n/alert_strings.dart' show AlertTier;
import 'package:munji_app/services/ai_service.dart' show AiReceived;
import 'package:munji_app/services/alert_outbox.dart';
import 'package:munji_app/services/alert_service.dart';
import 'package:munji_app/services/sos_service.dart' show SosAlert, SosSendState;

// The outbox (task 10, phase 1). The server is a fake AlertCall: the
// functions come in phase 2. Each test says what it expects, written before
// its first run, and what the run gave.

const _patient = 'patient1';
const _other = 'patient2';

/// The phone's list of unsent alerts, in memory.
class _Store implements OutboxStore {
  final saved = <OutboxAlert>[];
  final log = <String>[];

  @override
  Future<List<OutboxAlert>> load(String patientId) async =>
      [for (final a in saved) if (a.patientId == patientId) a];

  @override
  Future<void> add(OutboxAlert a) async {
    log.add('save');
    saved.add(a);
    log.add('saved');
  }

  @override
  Future<void> remove(String patientId, String eventId) async =>
      saved.removeWhere((a) => a.eventId == eventId);
}

/// Strips and reports, in memory (O6 uses the real files).
class _Files implements OutboxFiles {
  int strips = 0, reports = 0;

  /// What was kept, in order: strip or report, its patient, and for a strip
  /// its alert's eventId and its request's reason.
  final kept = <(String, String, String?, String?)>[];

  @override
  Future<void> saveStrip(String p, String id, AiStripOut s, DateTime wall,
      {String? eventId, String? sessionId}) async {
    strips++;
    kept.add(('strip', p, eventId, s.request.reason));
  }

  @override
  Future<void> saveReport(
      String p, String id, AiReportOut r, DateTime wall) async {
    reports++;
    kept.add(('report', p, null, null));
  }
}

/// `alert_raise` on a fake server.
class _Server {
  _Server(this.store);
  final _Store store;
  final requests = <Map<String, Object>>[];

  /// The functions called, checked after each test: an expect in here
  /// would run inside a pump, where flutter_test refuses it.
  final names = <String>[];
  int failures = 0; // calls that fail before one goes through
  bool down = false; // every call fails
  Completer<void>? gate; // calls wait for this

  Future<Object?> call(String name, Map<String, Object> request) async {
    names.add(name);
    store.log.add('send');
    requests.add(request);
    await gate?.future;
    if (down) throw StateError('no server');
    if (failures > 0) {
      failures--;
      throw StateError('no server');
    }
    return {'status': 'sent'};
  }

  List<Object?> get ids => [for (final r in requests) r['eventId']];
}

/// An alert as the decision layer makes it.
Alert _alert(String kind, String severity, String source,
        [Map<String, Object?>? evidence]) =>
    Alert(1000, kind, severity, source, '', evidence);

AiReceived _ai(Alert a, DateTime wall) =>
    AiReceived(AiAlertOut(a, 1000, serviceT: 1000), wall);

AiReceived _strip(RecordingRequest q, DateTime wall) => AiReceived(
    AiStripOut(q, Float64List(3), Int8List(3),
        firstSample: 0, complete: true, serviceT: q.start),
    wall);

AiReceived _report(String kind, DateTime wall) =>
    AiReceived(AiReportOut(kind, 1000, '{}', serviceT: 1000), wall);

void main() {
  late _Store store;
  late _Files files;
  late _Server server;
  late StreamController<AiReceived> outputs;
  late DateTime clock;

  setUp(() {
    store = _Store();
    files = _Files();
    server = _Server(store);
    // single-subscription, as MunjiDevice.aiOutputs
    outputs = StreamController<AiReceived>();
    clock = DateTime(2026, 12, 24, 12);
  });

  // Every call the outbox made was alert_raise.
  tearDown(() => expect(server.names.toSet().difference({'alert_raise'}),
      isEmpty));

  AlertOutbox outbox({OutboxFiles? f}) => AlertOutbox(
        outputs: () => outputs.stream,
        store: store,
        files: f ?? files,
        call: server.call,
        now: () => clock,
      );

  /// The clock and the timers move together.
  Future<void> wait(WidgetTester w, Duration d) async {
    clock = clock.add(d);
    await w.pump(d);
  }

  /// Pumps until [done]: the outbox's chain (save, show, call, answer) takes
  /// more than one pump on fake time. At most 20; a chain that has not
  /// finished by then fails the test.
  Future<void> settle(WidgetTester w, bool Function() done, String what) async {
    for (var i = 0; i < 20 && !done(); i++) {
      await w.pump();
    }
    if (!done()) fail('not done after 20 pumps: $what');
  }

  /// A running outbox for [_patient], stopped at the end of the test.
  AlertOutbox running() {
    final o = outbox()..listen();
    o.start(_patient);
    addTearDown(o.stop);
    return o;
  }

  Alert urgent() => _alert('sustained_tachycardia', 'warning', 'rate', {
        'value': 185.0,
        'caregiver': 'ask_patient_first',
      });

  testWidgets('O1 saved before alert_raise; a failed call leaves it saved',
      (w) async {
    // Expected (before the first run): the store's log is save, saved, send
    // in that order; the call fails; the alert is still in the store, and
    // its state is failed.
    // Result: as expected, in 3 runs out of 3 (24 Dec 2026).
    server.down = true;
    final o = running();
    outputs.add(_ai(urgent(), clock));
    await settle(
        w,
        () => store.log.contains('send') &&
            store.saved.length == 1 &&
            o.retryPending(store.saved.single.eventId),
        'the first call failed and the next one is waiting');

    expect(store.log, ['save', 'saved', 'send']);
    expect(store.saved, hasLength(1));
    final id = store.saved.single.eventId;
    expect(server.ids, [id]);
    expect(o.stateOf(id).value, SosSendState.failed);
    // The next attempt's timer: flutter_test wants no timer left when the
    // body ends, before addTearDown runs.
    o.stop();
    expect(o.retryPending(id), isFalse);
  });

  testWidgets('O2 retried with the same eventId until it goes through',
      (w) async {
    // Expected (before the first run): two failures, then through: 3 calls
    // (at 0, 5 s and 15 s), all with the same eventId; then the state is
    // sent and the store is empty.
    // Result: as expected, in 3 runs out of 3 (24 Dec 2026).
    server.failures = 2;
    final o = running();
    outputs.add(_ai(urgent(), clock));
    await settle(
        w,
        () => server.requests.length == 1 &&
            o.retryPending(server.ids.single as String),
        'the first call failed and the next one is waiting');
    final id = server.ids.single as String;
    expect(o.stateOf(id).value, SosSendState.failed);

    await wait(w, const Duration(seconds: 5));
    await settle(w, () => server.requests.length == 2 && o.retryPending(id),
        'the second call failed and the next one is waiting');
    expect(server.requests, hasLength(2));
    await wait(w, const Duration(seconds: 10));
    await settle(w, () => o.stateOf(id).value == SosSendState.sent,
        'the third call went through');

    expect(server.ids, [id, id, id]);
    expect(o.stateOf(id).value, SosSendState.sent);
    expect(store.saved, isEmpty);
  });

  testWidgets('O3 a new run sends what the last one left, not shown again',
      (w) async {
    // Expected (before the first run): an alert saved 10 minutes ago by an
    // earlier run is sent by a new outbox at start, once, with its own
    // eventId and kind; alerts() gives nothing; afterwards it is sent and
    // gone from the store.
    // Result: as expected, in 3 runs out of 3 (24 Dec 2026).
    final old = OutboxAlert(
      eventId: 'a' * 32,
      patientId: _patient,
      kind: 'AF/AFL',
      tier: AlertTier.urgent,
      caregiver: 'ask_patient_first',
      detectedAt: clock.subtract(const Duration(minutes: 10)),
      raise: true,
    );
    store.saved.add(old);
    final o = outbox()..listen();
    final shown = <PatientAlert>[];
    final sub = o.alerts(_patient).listen(shown.add);
    o.start(_patient);
    addTearDown(o.stop);
    await settle(
        w,
        () => o.stateOf(old.eventId).value == SosSendState.sent &&
            store.saved.isEmpty,
        'the saved alert was sent and removed');

    expect(server.ids, ['a' * 32]);
    expect(server.requests.single['kind'], 'AF/AFL');
    expect(server.requests.single['detectedAt'],
        old.detectedAt.millisecondsSinceEpoch);
    expect(shown, isEmpty);
    expect(o.stateOf(old.eventId).value, SosSendState.sent);
    expect(store.saved, isEmpty);
    unawaited(sub.cancel());
  });

  testWidgets('O4 older than an hour: never sent, expired', (w) async {
    // Expected (before the first run): an alert saved an hour and a minute
    // ago is never sent: 0 calls, state expired, removed from the store.
    // Result: as expected, in 3 runs out of 3 (24 Dec 2026).
    final old = OutboxAlert(
      eventId: 'b' * 32,
      patientId: _patient,
      kind: 'WCT',
      tier: AlertTier.emergent,
      caregiver: 'now',
      detectedAt: clock.subtract(const Duration(hours: 1, minutes: 1)),
      raise: true,
    );
    store.saved.add(old);
    final o = running();
    await settle(
        w,
        () => o.stateOf(old.eventId).value == SosSendState.expired &&
            store.saved.isEmpty,
        'the old alert expired and was removed');

    expect(server.requests, isEmpty);
    expect(o.stateOf(old.eventId).value, SosSendState.expired);
    expect(store.saved, isEmpty);
  });

  testWidgets('O4 the hour ends while retrying: the calls stop', (w) async {
    // Expected (before the first run): an alert detected 59 minutes ago, on
    // a server that is down: a few calls in the last minute, then at the
    // hour the state is expired; 10 more minutes bring no call.
    // Result: as expected, in 3 runs out of 3 (24 Dec 2026).
    server.down = true;
    final o = running();
    outputs.add(_ai(urgent(), clock.subtract(const Duration(minutes: 59))));
    await settle(
        w,
        () => server.requests.length == 1 &&
            o.retryPending(server.ids.single as String),
        'the first call failed and the next one is waiting');
    final id = server.ids.single as String;
    for (var i = 0; i < 6; i++) {
      await wait(w, const Duration(seconds: 15));
      await settle(
          w,
          () => o.retryPending(id) ||
              o.stateOf(id).value == SosSendState.expired,
          'the next call is waiting, or the hour is over');
    }
    expect(o.stateOf(id).value, SosSendState.expired);
    final calls = server.requests.length;
    expect(calls, greaterThan(1));
    for (var i = 0; i < 10; i++) {
      await wait(w, const Duration(minutes: 1));
      await w.pump();
    }
    expect(server.requests, hasLength(calls));
    await settle(w, () => store.saved.isEmpty, 'the expired alert was removed');
    expect(store.saved, isEmpty);
  });

  testWidgets('O5 listen twice: one listener, no StateError', (w) async {
    // Expected (before the first run): the outputs (single-subscription)
    // are listened to once; the second listen() throws nothing; one alert
    // is saved once.
    // Result: as expected, in 3 runs out of 3 (24 Dec 2026).
    var listens = 0;
    outputs = StreamController<AiReceived>(onListen: () => listens++);
    final o = outbox();
    o.listen();
    o.listen();
    o.start(_patient);
    addTearDown(o.stop);
    expect(listens, 1);
    expect(PatientAlertFeed.instance, same(o));

    outputs.add(_ai(urgent(), clock));
    await settle(w, () => server.requests.isNotEmpty && store.saved.isEmpty,
        'the alert was sent');
    expect(server.requests, hasLength(1));
  });

  testWidgets('O5 stop, then start again: the outputs stay listened to',
      (w) async {
    // Expected (before the first run): stop() leaves the one listener on
    // the outputs (listened once, cancelled never, still listened to);
    // after start() again, for the same patient and then another, each new
    // alert is shown and sent, and no StateError.
    // Result: as expected, in 3 runs out of 3 (24 Dec 2026).
    var listens = 0, cancels = 0;
    outputs = StreamController<AiReceived>(
        onListen: () => listens++, onCancel: () => cancels++);
    final o = outbox()..listen();
    addTearDown(o.stop);
    final shown = <PatientAlert>[];
    final sub = o.alerts(_patient).listen(shown.add);
    final sub2 = o.alerts(_other).listen(shown.add);

    o.start(_patient);
    outputs.add(_ai(urgent(), clock));
    await settle(w, () => server.requests.length == 1 && store.saved.isEmpty,
        'the first alert was sent');

    o.stop();
    expect(cancels, 0);
    expect(outputs.hasListener, isTrue);

    o.start(_patient);
    outputs.add(_ai(urgent(), clock));
    await settle(w, () => server.requests.length == 2 && store.saved.isEmpty,
        'the alert after start() again was sent');

    o.stop();
    o.start(_other);
    outputs.add(_ai(urgent(), clock));
    await settle(w, () => server.requests.length == 3 && store.saved.isEmpty,
        'the alert of the other patient was sent');

    expect(listens, 1);
    expect(cancels, 0);
    expect(outputs.hasListener, isTrue);
    expect([for (final a in shown) a.patientId], [_patient, _patient, _other]);
    expect(server.ids.toSet(), hasLength(3));
    unawaited(sub.cancel());
    unawaited(sub2.cancel());
  });

  testWidgets("an output is its session's patient's, not the signed-in one's",
      (w) async {
    // Expected (before the first run): A's session (AiSessionStart while A
    // is signed in): its alert is sent and its strip kept for A; after
    // stop() and start(B), A's last alert and last report, still before B's
    // AiSessionStart, are kept for A: the alert saved for A, shown to A
    // only, and not sent under B. After B's AiSessionStart, B's alert is
    // shown to B and sent, and B's report kept for B.
    // Result: as expected, in 3 runs out of 3 (24 Dec 2026).
    final o = outbox()..listen();
    addTearDown(o.stop);
    final shownA = <PatientAlert>[], shownB = <PatientAlert>[];
    final subA = o.alerts(_patient).listen(shownA.add);
    final subB = o.alerts(_other).listen(shownB.add);

    o.start(_patient);
    outputs
      ..add(AiReceived(const AiSessionStart(1, 0), clock))
      ..add(_ai(urgent(), clock))
      ..add(_strip(
          const RecordingRequest(1000, 970, 1030, 'sustained_tachycardia'),
          clock));
    await settle(
        w,
        () => server.requests.length == 1 &&
            store.saved.isEmpty &&
            files.kept.length == 1,
        "A's alert sent and strip kept");

    o.stop();
    o.start(_other);
    outputs
      ..add(_ai(urgent(), clock)) // A's last alert
      ..add(_report('final', clock)); // A's last report
    await settle(w, () => files.kept.length == 2 && store.saved.length == 1,
        "A's last alert and report kept");

    outputs
      ..add(AiReceived(const AiSessionStart(1, 0), clock))
      ..add(_ai(urgent(), clock))
      ..add(_report('periodic', clock));
    await settle(
        w,
        () => files.kept.length == 3 &&
            server.requests.length == 2 &&
            store.saved.length == 1,
        "B's alert sent and report kept");

    expect([for (final k in files.kept) (k.$1, k.$2)], [
      ('strip', _patient),
      ('report', _patient),
      ('report', _other),
    ]);
    expect(shownA, hasLength(2));
    expect(shownB, hasLength(1));
    expect(store.saved.single.patientId, _patient);
    expect(store.saved.single.eventId, shownA[1].eventId);
    expect(server.ids, [shownA[0].eventId, shownB.single.eventId]);
    unawaited(subA.cancel());
    unawaited(subB.cancel());
  });

  testWidgets('two alerts at one moment: each strip names its own alert',
      (w) async {
    // Expected (before the first run): pause and AF/AFL at t 1000, both
    // with the window 970-1030; their strips, in the other order, each
    // carry the eventId of the alert of its own kind; a fast_narrow strip
    // of the same window, with no alert of its own, carries none.
    // Result: as expected, in 3 runs out of 3 (24 Dec 2026).
    final o = running();
    final shown = <PatientAlert>[];
    final sub = o.alerts(_patient).listen(shown.add);
    const window = {'start': 970.0, 'end': 1030.0};
    outputs
      ..add(_ai(
          _alert('pause', 'warning', 'rate',
              {'value': 3.5, 'caregiver': 'ask_patient_first', 'save_ecg': window}),
          clock))
      ..add(_ai(
          _alert('AF/AFL', 'warning', 'rhythm',
              {'caregiver': 'ask_patient_first', 'save_ecg': window}),
          clock))
      ..add(_strip(const RecordingRequest(1000, 970, 1030, 'AF/AFL'), clock))
      ..add(_strip(const RecordingRequest(1000, 970, 1030, 'pause'), clock))
      ..add(_strip(
          const RecordingRequest(1000, 970, 1030, 'fast_narrow'), clock));
    await settle(
        w,
        () => files.kept.length == 3 &&
            server.requests.length == 2 &&
            store.saved.isEmpty,
        'both alerts sent and the three strips kept');

    final idOf = {for (final a in shown) a.kind: a.eventId};
    expect(idOf.keys.toSet(), {'pause', 'AF/AFL'});
    expect(idOf['pause'], isNot(idOf['AF/AFL']));
    expect([for (final k in files.kept) (k.$4, k.$3)], [
      ('AF/AFL', idOf['AF/AFL']),
      ('pause', idOf['pause']),
      ('fast_narrow', null),
    ]);
    unawaited(sub.cancel());
  });

  test('O6 health and sessions not kept; strips and reports in files',
      () async {
    // Expected (before the first run): the health and the two session
    // outputs leave nothing; the alert's strip and a report are each one
    // JSON file in munji_outbox/patient1, with uploaded false, the strip's
    // samples and flags as they were, the strip naming its alert's eventId;
    // no .tmp file is left.
    // Result: as expected, in 3 runs out of 3 (24 Dec 2026).
    TestWidgetsFlutterBinding.ensureInitialized();
    final tmp = await Directory.systemTemp.createTemp('outbox_test');
    addTearDown(() => tmp.delete(recursive: true));
    final dir = DirOutboxFiles(root: () async => tmp);
    clock = DateTime.now();
    final o = outbox(f: dir)..listen();
    o.start(_patient);
    addTearDown(o.stop);

    final a = _alert('WCT', 'critical', 'beats', {
      'bpm': 190.0,
      'caregiver': 'now',
      'save_ecg': {'start': 970.0, 'end': 1030.0},
    });
    outputs
      ..add(AiReceived(
          AiHealthOut(1000, 1, 1, 1, 1, 1, const {}, serviceT: 1000), clock))
      ..add(AiReceived(const AiSessionStart(1, 0), clock))
      ..add(AiReceived(
          const AiSessionFailed(1, 5, 'software_error', 'm', 's', {}), clock))
      ..add(_ai(a, clock))
      ..add(AiReceived(
          AiStripOut(
            RecordingRequest(1000, 970, 1030, 'WCT'),
            Float64List.fromList([0.25, -1.5, double.nan]),
            Int8List.fromList([0, 1, -1]),
            firstSample: 242500,
            complete: true,
            serviceT: 970,
          ),
          clock))
      ..add(AiReceived(
          AiReportOut('periodic', 1000, '{"beats":1}', serviceT: 1000),
          clock));

    // Real time here (files): wait for both files and for the alert's call
    // and removal, at most 2 s; not there by then fails the test.
    final patientDir = Directory('${tmp.path}/munji_outbox/$_patient');
    List<String> finals() => !patientDir.existsSync()
        ? const []
        : [
            for (final f in patientDir.listSync().whereType<File>())
              if (f.path.endsWith('.json')) f.uri.pathSegments.last
          ];
    bool done() =>
        finals().any((n) => n.startsWith('strip_')) &&
        finals().any((n) => n.startsWith('report_')) &&
        server.requests.length == 1 &&
        store.saved.isEmpty;
    for (var i = 0; i < 100 && !done(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    if (!done()) fail('files, call and removal not done after 2 s');
    final names = [
      for (final f in patientDir.listSync().whereType<File>())
        f.uri.pathSegments.last
    ]..sort();
    expect(names, hasLength(2));
    expect(names.any((n) => n.endsWith('.tmp')), isFalse);
    expect(names[0], startsWith('report_'));
    expect(names[1], startsWith('strip_'));

    final report = jsonDecode(
        File('${patientDir.path}/${names[0]}').readAsStringSync()) as Map;
    expect(report['uploaded'], false);
    expect(report['kind'], 'periodic');
    expect(report['json'], '{"beats":1}');

    final strip = jsonDecode(
        File('${patientDir.path}/${names[1]}').readAsStringSync()) as Map;
    expect(strip['uploaded'], false);
    expect(strip['samples'], 3);
    expect(strip['firstSample'], 242500);
    expect(strip['request'],
        {'t': 1000.0, 'start': 970.0, 'end': 1030.0, 'reason': 'WCT'});
    expect(strip['eventId'], server.ids.single);
    final mv = ByteData.sublistView(base64Decode(strip['mv'] as String));
    expect(mv.getFloat64(0, Endian.little), 0.25);
    expect(mv.getFloat64(8, Endian.little), -1.5);
    expect(mv.getFloat64(16, Endian.little).isNaN, isTrue);
    expect(Int8List.sublistView(base64Decode(strip['flags'] as String)),
        [0, 1, -1]);
    // the alert itself was sent and is no longer waiting
    expect(store.saved, isEmpty);
  });

  testWidgets('O7 each alert once, after it is saved, before the server',
      (w) async {
    // Expected (before the first run): two alerts reach alerts(patient1)
    // once each, in order, each already in the store when it comes, while
    // both calls still wait for the server; alerts(patient2) gets nothing.
    // Result: as expected, in 3 runs out of 3 (24 Dec 2026).
    server.gate = Completer<void>();
    final o = running();
    final shown = <PatientAlert>[];
    final savedWhenShown = <bool>[];
    final sub = o.alerts(_patient).listen((a) {
      shown.add(a);
      savedWhenShown.add(store.saved.any((s) => s.eventId == a.eventId));
    });
    final otherShown = <PatientAlert>[];
    final sub2 = o.alerts(_other).listen(otherShown.add);

    outputs
      ..add(_ai(urgent(), clock))
      ..add(_ai(
          _alert('asystole', 'critical', 'rate',
              {'value': 6.5, 'caregiver': 'now'}),
          clock));
    await settle(w, () => shown.length == 2 && server.requests.length == 2,
        'both shown and both called');

    expect([for (final a in shown) a.kind], ['sustained_tachycardia', 'asystole']);
    expect(shown.map((a) => a.eventId).toSet(), hasLength(2));
    expect(savedWhenShown, [true, true]);
    expect(server.requests, hasLength(2)); // called, no answer yet
    expect(o.stateOf(shown[0].eventId).value, SosSendState.sending);
    expect(otherShown, isEmpty);

    server.gate!.complete();
    await settle(
        w,
        () => shown.every(
            (a) => o.stateOf(a.eventId).value == SosSendState.sent),
        'both sent');
    expect(shown, hasLength(2)); // not shown again once sent
    unawaited(sub.cancel());
    unawaited(sub2.cancel());
  });

  testWidgets('O8 no emergent alert goes as ask_patient_first', (w) async {
    // Expected (before the first run): each emergent kind, even with
    // ask_patient_first in its evidence, is sent with caregiver now and
    // tier emergent.
    // Result: as expected, in 3 runs out of 3 (24 Dec 2026).
    running();
    for (final kind in ['VF/VT', 'WCT', 'asystole', 'profound_bradycardia']) {
      outputs.add(_ai(
          _alert(kind, 'critical', 'rate', {'caregiver': 'ask_patient_first'}),
          clock));
    }
    await settle(w, () => server.requests.length == 4 && store.saved.isEmpty,
        'all four sent');
    expect(server.requests, hasLength(4));
    for (final r in server.requests) {
      expect(r['tier'], 'emergent', reason: '${r['kind']}');
      expect(r['caregiver'], 'now', reason: '${r['kind']}');
    }
  });

  testWidgets('the kind table: what is sent, its tier, route and heart rate',
      (w) async {
    // Expected (before the first run): every kind of the plan's table is
    // shown to the patient; all but poor_signal and small_signal are sent
    // once, with source ai, modelVersion app-ai-2026-12, detectedAt in ms,
    // and the tier, caregiver and hrAtEvent of the table; no log line has a
    // heart rate, "bpm" or the evidence.
    // Result: as expected, in 3 runs out of 3 (24 Dec 2026).
    // Changed before the next run (24 Dec 2026): modelVersion is now
    // munji-ai-4da96f1 (asked for), and each eventId is checked against
    // ^[0-9a-f]{32}$ instead of its length alone.
    // Result: as expected, in 3 runs out of 3 (24 Dec 2026).
    final logs = <String>[];
    final print = debugPrint;
    debugPrint = (String? m, {int? wrapWidth}) => logs.add(m ?? '');
    try {
      final o = running();
      final shown = <String>[];
      final sub = o.alerts(_patient).listen((a) => shown.add(a.kind));

      // kind: (alert, sent, tier, caregiver, hrAtEvent)
      final table = <String, (Alert, bool, String, String, double?)>{
        'VF/VT': (_alert('VF/VT', 'critical', 'shockable', {'bpm': 181.25, 'caregiver': 'now'}), true, 'emergent', 'now', 181.25),
        'WCT': (_alert('WCT', 'critical', 'beats', {'bpm': 191.25, 'caregiver': 'now'}), true, 'emergent', 'now', 191.25),
        'asystole': (_alert('asystole', 'critical', 'rate', {'value': 6.75, 'caregiver': 'now'}), true, 'emergent', 'now', null),
        'profound_bradycardia': (_alert('profound_bradycardia', 'critical', 'rate', {'value': 27.25, 'caregiver': 'now'}), true, 'emergent', 'now', 27.25),
        'pause': (_alert('pause', 'warning', 'rate', {'value': 3.75, 'caregiver': 'ask_patient_first'}), true, 'urgent', 'ask_patient_first', null),
        'sustained_bradycardia': (_alert('sustained_bradycardia', 'warning', 'rate', {'value': 37.25, 'caregiver': 'ask_patient_first'}), true, 'urgent', 'ask_patient_first', 37.25),
        'sustained_tachycardia': (_alert('sustained_tachycardia', 'warning', 'rate', {'value': 187.25, 'caregiver': 'ask_patient_first'}), true, 'urgent', 'ask_patient_first', 187.25),
        'AF/AFL': (_alert('AF/AFL', 'warning', 'rhythm', {'p_af': 0.93, 'caregiver': 'ask_patient_first'}), true, 'urgent', 'ask_patient_first', null),
        'fast_narrow': (_alert('fast_narrow', 'warning', 'fast_narrow', {'bpm': 171.25, 'caregiver': 'ask_patient_first'}), true, 'urgent', 'ask_patient_first', 171.25),
        'check_patch': (_alert('check_patch', 'info', 'device', {'cause': 'patch', 'audience': 'patient_and_caregiver'}), true, 'tech', 'now', null),
        'small_signal_persistent': (_alert('small_signal_persistent', 'info', 'device', {'qrs_mv': 0.15, 'audience': 'caregiver'}), true, 'tech', 'now', null),
        'monitoring_restart': (_alert('monitoring_restart', 'info', 'device'), true, 'tech', 'now', null),
        'monitoring_stopped': (_alert('monitoring_stopped', 'warning', 'device'), true, 'tech', 'now', null),
        'poor_signal': (_alert('poor_signal', 'info', 'device', {'audience': 'patient'}), false, 'tech', 'now', null),
        'small_signal': (_alert('small_signal', 'info', 'device', {'qrs_mv': 0.15, 'audience': 'patient'}), false, 'tech', 'now', null),
      };
      for (final MapEntry(key: kind, value: row) in table.entries) {
        outputs.add(kind.startsWith('monitoring_')
            ? AiReceived(AiNoticeOut(row.$1, 1000), clock)
            : _ai(row.$1, clock));
      }
      await settle(
          w,
          () => shown.length == table.length &&
              server.requests.length ==
                  table.values.where((r) => r.$2).length &&
              store.saved.isEmpty,
          'every kind shown, the sent ones sent');

      expect(shown, table.keys.toList());
      final sent = {for (final r in server.requests) r['kind']: r};
      expect(sent.keys.toSet(),
          {for (final e in table.entries) if (e.value.$2) e.key});
      expect(server.requests, hasLength(sent.length)); // once each
      for (final MapEntry(key: kind, value: row) in table.entries) {
        final r = sent[kind];
        if (r == null) continue;
        expect(r['tier'], row.$3, reason: kind);
        expect(r['caregiver'], row.$4, reason: kind);
        expect(r['hrAtEvent'], row.$5, reason: kind);
        expect(r['source'], 'ai', reason: kind);
        expect(r['modelVersion'], 'munji-ai-4da96f1', reason: kind);
        expect(r['detectedAt'], clock.millisecondsSinceEpoch, reason: kind);
        expect(r['eventId'], matches(_eventIdShape), reason: kind);
      }
      expect(store.saved, isEmpty); // sent, or kept for the patient alone
      unawaited(sub.cancel());
    } finally {
      debugPrint = print;
    }
    for (final hr in ['181.25', '191.25', '27.25', '37.25', '187.25',
        '171.25', '6.75', '3.75', 'bpm', 'p_af', 'qrs_mv']) {
      expect(logs.where((l) => l.contains(hr)), isEmpty, reason: hr);
    }
    expect(logs, isNotEmpty);
  });

  test('eventId and modelVersion as the server and Storage take them', () {
    // Expected (before the first run): 1000 outbox ids (alerts, strips and
    // reports share newOutboxId) all match ^[0-9a-f]{32}$ and are all
    // different; SosAlert's id has the same shape; an alert made from the
    // AI and its alert_raise request carry such an id; aiModelVersion is
    // munji-ai-4da96f1 and matches ^[A-Za-z0-9._-]{1,64}$, in the request
    // too.
    // Result: as expected, in 3 runs out of 3 (24 Dec 2026).
    final ids = [for (var i = 0; i < 1000; i++) newOutboxId()];
    for (final id in ids) {
      expect(id, matches(_eventIdShape));
    }
    expect(ids.toSet(), hasLength(1000));
    expect(SosAlert.create(_patient).eventId, matches(_eventIdShape));

    final a = OutboxAlert.fromAi(urgent(), clock, _patient);
    expect(a.eventId, matches(_eventIdShape));
    final request = a.toRequest();
    expect(request['eventId'], matches(_eventIdShape));

    expect(aiModelVersion, 'munji-ai-4da96f1');
    final versionShape = RegExp(r'^[A-Za-z0-9._-]{1,64}$');
    expect(aiModelVersion, matches(versionShape));
    expect(request['modelVersion'], matches(versionShape));
  });
}

/// The eventId the server and the Storage rules take (SosAlert's shape).
final _eventIdShape = RegExp(r'^[0-9a-f]{32}$');
