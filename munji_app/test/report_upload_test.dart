import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cloud_functions/cloud_functions.dart'
    show FirebaseFunctionsException;
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/ai/ai_session.dart';
import 'package:munji_app/ai/decision_layer.dart' show RecordingRequest;
import 'package:munji_app/services/ai_service.dart' show AiReceived;
import 'package:munji_app/services/alert_outbox.dart';
import 'package:munji_app/services/report_uploader.dart';
import 'package:munji_app/services/strip_uploader.dart';

// The AI's wear reports and example strips go to the server (task R3).
// `ai_report_save` and Storage are fakes, the clock and the timers are
// fakes, the files are real, in a temp folder. Each test says what it
// expects, written before its first run, and what the run gave.

const _patient = 'patient1';
const _eventId = '0123456789abcdef0123456789abcdef';
const _t0 = 1798200000000; // 25 Dec 2026 12:00 UTC
const _hex = r'[0-9a-f]{32}';

/// A report's text, with values no log may carry.
String _reportJson(int beats) =>
    jsonEncode({'rhythm_windows': 19, 'beats': {'N': beats}, 'pvc_burden': 0.123});

/// Every log line of S1 to S11, for S10.
final _allLogs = <String>[];

/// A timer that runs only when the test says so.
class _Timer implements Timer {
  _Timer(this.duration, this._callback);
  final Duration duration;
  final void Function() _callback;
  bool _active = true;

  void fire() {
    if (!_active) return;
    _active = false;
    _callback();
  }

  @override
  void cancel() => _active = false;

  @override
  bool get isActive => _active;

  @override
  int get tick => 0;
}

/// `ai_report_save`, with the server's rules (aiReports.js).
class _Server {
  final requests = <Map<String, Object>>[];
  final stored = <String, (String, num)>{};
  int failures = 0;
  bool rejects = false;

  /// When set: the answer, whatever is stored (S11b).
  (String, num)? answerAlways;

  Future<Object?> call(String name, Map<String, Object> r) async {
    expect(name, 'ai_report_save');
    requests.add(Map.of(r));
    if (failures > 0) {
      failures--;
      throw FirebaseFunctionsException(message: 'unavailable', code: 'unavailable');
    }
    if (rejects) {
      throw FirebaseFunctionsException(message: 'too-large', code: 'invalid-argument');
    }
    final id = r['sessionId'] as String;
    final kind = r['kind'] as String;
    final at = r['atSec'] as num;
    final s = stored[id];
    if (s == null ||
        !(s.$1 == 'final' || s.$1 == 'error') &&
            at >= s.$2 &&
            !(at == s.$2 && kind == s.$1)) {
      stored[id] = (kind, at);
    }
    final a = answerAlways ?? stored[id]!;
    return {'kind': a.$1, 'atSec': a.$2};
  }
}

/// Storage and Firestore for StripUploader: every put lands and its
/// document appears.
class _Backend implements StripBackend {
  final puts = <({String path, String contentType, Map<String, String> meta})>[];
  final docs = <String>{};

  @override
  Future<void> put(String path, Uint8List bytes,
      {required String contentType,
      required Map<String, String> customMetadata}) async {
    puts.add((path: path, contentType: contentType, meta: customMetadata));
    final m = RegExp(r'^patients/([^/]+)/recordings/([^/]+)\.ecg$').firstMatch(path)!;
    docs.add('users/${m[1]}/recordings/${m[2]}');
  }

  @override
  Future<bool> documentAppears(String path, Duration limit) async =>
      docs.contains(path);

  @override
  Future<bool> documentExists(String path) async => docs.contains(path);

  @override
  Future<bool> objectExists(String path) async => true;
}

class _Sink implements ReportSink {
  final saved = <String>[];
  final started = <(String, String)>[];
  @override
  void reportSaved(String patientId) => saved.add(patientId);
  @override
  void sessionStarted(String patientId, String sessionId) =>
      started.add((patientId, sessionId));
}

class _StripSink implements StripSink {
  @override
  void stripSaved(String patientId) {}
}

class _Store implements OutboxStore {
  @override
  Future<List<OutboxAlert>> load(String patientId) async => [];
  @override
  Future<void> add(OutboxAlert a) async {}
  @override
  Future<void> remove(String patientId, String eventId) async {}
}

AiReportOut _report(String kind, double at, {int beats = 1}) =>
    AiReportOut(kind, at, _reportJson(beats), serviceT: 1000 + at);

AiStripOut _strip(String reason) => AiStripOut(
      RecordingRequest(1000, 995, 1005, reason),
      Float64List.fromList([0.5, double.nan]),
      Int8List.fromList([0, 2]),
      firstSample: 248750,
      complete: true,
      serviceT: 995,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;
  late DirOutboxFiles files;
  late _Server server;
  late List<_Timer> timers;
  late DateTime clock;
  late List<String> logs;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('report_upload_test');
    files = DirOutboxFiles(root: () async => tmp);
    server = _Server();
    timers = [];
    clock = DateTime.fromMillisecondsSinceEpoch(_t0);
    logs = [];
    final old = debugPrint;
    debugPrint = (String? m, {int? wrapWidth}) {
      if (m != null) logs.add(m);
    };
    addTearDown(() {
      debugPrint = old;
      _allLogs.addAll(logs);
    });
  });

  tearDown(() => tmp.delete(recursive: true));

  Timer timer(Duration d, void Function() f) {
    final t = _Timer(d, f);
    timers.add(t);
    return t;
  }

  ReportUploader uploader() {
    final u = ReportUploader(
      call: server.call,
      files: files,
      now: () => clock,
      timer: timer,
    );
    addTearDown(u.stop);
    return u;
  }

  Future<Directory> dir() => files.dirOf(_patient);

  List<String> names(Directory d) => [
        for (final f in d.listSync().whereType<File>()) f.uri.pathSegments.last
      ]..sort();

  Map<String, Object?> readJson(File f) =>
      jsonDecode(f.readAsStringSync()) as Map<String, Object?>;

  Future<File> saveReport(String sid, AiReportOut r, [DateTime? wall]) async {
    await files.saveReport(_patient, sid, r, wall ?? clock);
    return files.reportFileOf(_patient, sid);
  }

  List<_Timer> active() => [for (final t in timers) if (t.isActive) t];

  test('S1 each wear its own id, in each file after its start', () async {
    // Expected (before the first run): two AiSessionStart, a report and an
    // example strip after each: the report sink told sessionStarted twice,
    // with two different 32-hex ids; report_<id1>.json and a strip file
    // with sessionId id1, then report_<id2>.json and a strip file with
    // sessionId id2; 4 files, no .tmp.
    // Result: as expected, first run and 3 runs after (25 Dec 2026).
    final sink = _Sink();
    final outputs = StreamController<AiReceived>();
    final o = AlertOutbox(
      outputs: () => outputs.stream,
      store: _Store(),
      files: files,
      call: (n, r) async => null,
      now: () => clock,
      strips: _StripSink(),
      reports: sink,
    )..listen();
    o.start(_patient);
    addTearDown(o.stop);

    outputs
      ..add(AiReceived(const AiSessionStart(1, 0), clock))
      ..add(AiReceived(_report('periodic', 300), clock))
      ..add(AiReceived(_strip('example:PVC'), clock));
    final d = await dir();
    bool count(int n) => names(d).where((x) => x.endsWith('.json')).length == n;
    for (var i = 0; i < 100 && !count(2); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    outputs
      ..add(AiReceived(const AiSessionStart(2, 400), clock))
      ..add(AiReceived(_report('periodic', 300), clock))
      ..add(AiReceived(_strip('example:couplet'), clock));
    for (var i = 0; i < 100 && !count(4); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }

    expect(sink.started, hasLength(2));
    final [(p1, id1), (p2, id2)] = sink.started;
    expect([p1, p2], [_patient, _patient]);
    expect(id1, matches('^$_hex\$'));
    expect(id2, matches('^$_hex\$'));
    expect(id1, isNot(id2));

    final all = names(d);
    expect(all, hasLength(4));
    expect(all.any((n) => n.endsWith('.tmp')), isFalse);
    expect(all, containsAll(['report_$id1.json', 'report_$id2.json']));
    final strips = [
      for (final n in all)
        if (n.startsWith('strip_')) readJson(File('${d.path}/$n'))
    ];
    final byReason = {
      for (final s in strips) (s['request'] as Map)['reason']: s['sessionId']
    };
    expect(byReason, {'example:PVC': id1, 'example:couplet': id2});
    expect(readJson(File('${d.path}/report_$id1.json'))['sessionId'], id1);
    expect(readJson(File('${d.path}/report_$id2.json'))['sessionId'], id2);
    expect(sink.saved, [_patient, _patient]);
    await outputs.close();
  });

  test('S2 13 periodic reports of a wear in an hour: one file, one send',
      () async {
    // Expected (before the first run): 13 periodic reports of one wear,
    // 4.5 min apart (0 to 54 min), each saved then told: one file, holding
    // the last (atSec 3900); one send in that hour, the first (atSec 300);
    // a timer for the rest of the hour is waiting. When the hour is over
    // (the clock at 60 min, the timer fired): a second send, of the last
    // report, atSec 3900.
    // Result: as expected, first run and 3 runs after (25 Dec 2026).
    const sid = 'a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0a0';
    final u = uploader()..start(_patient);
    u.sessionStarted(_patient, sid);
    await u.settled();
    for (var i = 1; i <= 13; i++) {
      await saveReport(sid, _report('periodic', 300.0 * i, beats: i));
      u.reportSaved(_patient);
      await u.settled();
      if (i < 13) clock = clock.add(const Duration(seconds: 270));
    }
    expect(names(await dir()), ['report_$sid.json']);
    final f = await files.reportFileOf(_patient, sid);
    expect(readJson(f)['atSec'], 3900.0);
    expect(server.requests, hasLength(1));
    expect(server.requests.single['atSec'], 300.0);
    expect(active(), hasLength(1));

    clock = DateTime.fromMillisecondsSinceEpoch(_t0).add(const Duration(hours: 1));
    active().single.fire();
    await u.settled();
    expect(server.requests, hasLength(2));
    expect(server.requests[1]['atSec'], 3900.0);
    expect(f.existsSync(), isTrue);
  });

  test('S3 a final: at once, then the file is gone', () async {
    // Expected (before the first run): a periodic sent (the first of its
    // wear), then 10 min later a final: sent at once, with no hour's wait;
    // the answer {final, 1200}; then the file is gone and no timer waits.
    // Result: as expected, first run and 3 runs after (25 Dec 2026).
    const sid = 'b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1b1';
    final u = uploader()..start(_patient);
    u.sessionStarted(_patient, sid);
    await saveReport(sid, _report('periodic', 600));
    u.reportSaved(_patient);
    await u.settled();
    clock = clock.add(const Duration(minutes: 10));
    final f = await saveReport(sid, _report('final', 1200));
    u.reportSaved(_patient);
    await u.settled();
    expect(server.requests.map((r) => r['kind']), ['periodic', 'final']);
    expect(server.stored[sid], ('final', 1200.0));
    expect(f.existsSync(), isFalse);
    expect(active(), isEmpty);
  });

  test('S4 a failed send, then through: the same request, 5 s later', () async {
    // Expected (before the first run): the first send fails; a wait of
    // exactly 5 s is asked for; the file is still there; when it ends, a
    // second send with the same request, field for field; it goes through
    // and the periodic file is kept, with lastSentAtMs the clock's.
    // Result: as expected, first run and 3 runs after (25 Dec 2026).
    const sid = 'c2c2c2c2c2c2c2c2c2c2c2c2c2c2c2c2';
    server.failures = 1;
    final f = await saveReport(sid, _report('periodic', 300));
    final u = uploader()..start(_patient);
    await u.settled();
    expect(server.requests, hasLength(1));
    expect(active().map((t) => t.duration), [const Duration(seconds: 5)]);
    expect(f.existsSync(), isTrue);

    clock = clock.add(const Duration(seconds: 5));
    active().single.fire();
    await u.settled();
    expect(server.requests, hasLength(2));
    expect(server.requests[1], server.requests[0]);
    expect(f.existsSync(), isTrue);
    expect(readJson(f)['lastSentAtMs'], clock.millisecondsSinceEpoch);
  });

  test('S5 invalid-argument: kept as rejected, never sent again', () async {
    // Expected (before the first run): the server answers invalid-argument
    // (reason too-large): the file is kept with uploadState rejected and its
    // report as it was; no timer; no send after it: not on a reportSaved,
    // not after stop() and start(), not from a new uploader.
    // Result: as expected, first run and 3 runs after (25 Dec 2026).
    const sid = 'd3d3d3d3d3d3d3d3d3d3d3d3d3d3d3d3';
    server.rejects = true;
    final f = await saveReport(sid, _report('final', 900));
    final u = uploader()..start(_patient);
    await u.settled();
    expect(server.requests, hasLength(1));
    final j = readJson(f);
    expect(j['uploadState'], 'rejected');
    expect(j['json'], _reportJson(1));
    expect(active(), isEmpty);

    server.rejects = false;
    u.reportSaved(_patient);
    await u.settled();
    u
      ..stop()
      ..start(_patient);
    await u.settled();
    final again = uploader()..start(_patient);
    await again.settled();
    expect(server.requests, hasLength(1));
    expect(f.existsSync(), isTrue);
  });

  test('S6 the request: exactly the file', () async {
    // Expected (before the first run): the request has exactly sessionId,
    // kind, atSec, startedAtMs, modelVersion and json, each equal to the
    // file's; startedAtMs is the report's wall less atSec (wall 12:00:00,
    // atSec 300.5: 300,500 ms before); modelVersion aiModelVersion.
    // Result: as expected, first run and 3 runs after (25 Dec 2026).
    const sid = 'e4e4e4e4e4e4e4e4e4e4e4e4e4e4e4e4';
    final f = await saveReport(sid, _report('snapshot', 300.5));
    final u = uploader()..start(_patient);
    await u.settled();
    final r = server.requests.single;
    final j = readJson(f);
    expect(r.keys.toSet(),
        {'sessionId', 'kind', 'atSec', 'startedAtMs', 'modelVersion', 'json'});
    for (final k in r.keys) {
      expect(r[k], j[k], reason: k);
    }
    expect(r['sessionId'], sid);
    expect(r['kind'], 'snapshot');
    expect(r['atSec'], 300.5);
    expect(r['startedAtMs'], _t0 - 300500);
    expect(r['modelVersion'], aiModelVersion);
    expect(r['json'], _reportJson(1));
  });

  test('S7 an example strip with its wear: uploaded with its metadata', () async {
    // Expected (before the first run): an example:PVC strip with a
    // sessionId: one put, at patients/patient1/recordings/<id>.ecg,
    // contentType application/octet-stream, customMetadata exactly kind
    // example, sessionId, exampleKind PVC, modelVersion aiModelVersion; the
    // file deleted once the document is there.
    // Result: as expected, first run and 3 runs after (25 Dec 2026).
    const sid = 'f5f5f5f5f5f5f5f5f5f5f5f5f5f5f5f5';
    final id = newOutboxId();
    await files.saveStrip(_patient, id, _strip('example:PVC'), clock,
        sessionId: sid);
    final backend = _Backend();
    final s = StripUploader(backend: backend, files: files, now: () => clock,
        timer: timer);
    addTearDown(s.stop);
    s.start(_patient);
    await s.settled();
    expect(backend.puts, hasLength(1));
    final p = backend.puts.single;
    expect(p.path, 'patients/$_patient/recordings/$id.ecg');
    expect(p.contentType, 'application/octet-stream');
    expect(p.meta, {
      'kind': 'example',
      'sessionId': sid,
      'exampleKind': 'PVC',
      'modelVersion': aiModelVersion,
    });
    expect(names(await dir()), isEmpty);
  });

  test('S8 the files from before R3', () async {
    // Expected (before the first run): a report file and an example:PVC
    // strip, both with no sessionId (as R2's outbox wrote them), and an
    // alert strip with no sessionId. With both uploaders started: the first
    // two deleted, one log line each ("old: deleted"); no report sent; the
    // alert strip uploaded with R2's metadata exactly (kind event, eventId,
    // alertKind VF/VT, tier emergent, modelVersion), its file deleted.
    // Result: as expected, first run and 3 runs after (25 Dec 2026).
    final d = await dir();
    final oldReport = newOutboxId();
    File('${d.path}/report_$oldReport.json').writeAsStringSync(jsonEncode({
      'id': oldReport,
      'patientId': _patient,
      'kind': 'periodic',
      'wall': _t0,
      'serviceT': 1300.0,
      'json': _reportJson(1),
      'uploaded': false,
    }));
    final oldExample = newOutboxId();
    await files.saveStrip(_patient, oldExample, _strip('example:PVC'), clock);
    final alert = newOutboxId();
    await files.saveStrip(_patient, alert, _strip('VF/VT'), clock,
        eventId: _eventId);

    final backend = _Backend();
    final s = StripUploader(backend: backend, files: files, now: () => clock,
        timer: timer);
    addTearDown(s.stop);
    final u = uploader()..start(_patient);
    await u.settled();
    s.start(_patient);
    await s.settled();

    expect(server.requests, isEmpty);
    expect(names(d), isEmpty);
    expect(backend.puts.map((p) => p.path),
        ['patients/$_patient/recordings/$alert.ecg']);
    expect(backend.puts.single.meta, {
      'kind': 'event',
      'eventId': _eventId,
      'alertKind': 'VF/VT',
      'tier': 'emergent',
      'modelVersion': aiModelVersion,
    });
    expect(logs.where((l) => l.contains('old: deleted')).toList()..sort(), [
      '[reports] report $oldReport old: deleted',
      '[strips] strip $oldExample old: deleted',
    ]..sort());
  });

  test('S11 a wear that is over: its last report at once, then deleted',
      () async {
    // Expected (before the first run): wear A's first report sent; 40 min
    // later a newer one of A is saved and waits (its hour is not over);
    // then wear B starts: A's report is sent at once (atSec 2700); after
    // the answer with the same atSec, A's file is deleted. B's first report
    // is sent and B's file stays. Sends: A 300, A 2700, B 300.
    // Result: as expected, first run and 3 runs after (25 Dec 2026).
    const a = '1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a';
    const b = '2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b';
    final u = uploader()..start(_patient);
    u.sessionStarted(_patient, a);
    await saveReport(a, _report('periodic', 300));
    u.reportSaved(_patient);
    await u.settled();
    clock = clock.add(const Duration(minutes: 40));
    final fa = await saveReport(a, _report('periodic', 2700));
    u.reportSaved(_patient);
    await u.settled();
    expect(server.requests, hasLength(1));
    expect(fa.existsSync(), isTrue);

    u.sessionStarted(_patient, b);
    await u.settled();
    expect(server.requests, hasLength(2));
    expect((server.requests[1]['sessionId'], server.requests[1]['atSec']),
        (a, 2700.0));
    expect(fa.existsSync(), isFalse);

    final fb = await saveReport(b, _report('periodic', 300));
    u.reportSaved(_patient);
    await u.settled();
    expect([
      for (final r in server.requests) (r['sessionId'], r['atSec'])
    ], [(a, 300.0), (a, 2700.0), (b, 300.0)]);
    expect(fb.existsSync(), isTrue);
    expect(names(await dir()), ['report_$b.json']);
  });

  test('S11b a wear that is over, answered lower: kept, tried again', () async {
    // Expected (before the first run): wear A is over (B started); A's
    // report (atSec 2700) is sent at once, and the answer has a lower atSec
    // (1500): A's file is kept and a wait of 5 s is asked for, as after a
    // failure. When the answer is A's own atSec, after that wait: deleted.
    // Result: as expected, first run and 3 runs after (25 Dec 2026).
    const a = '3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c';
    const b = '4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d4d';
    final fa = await saveReport(a, _report('periodic', 2700));
    server.answerAlways = ('periodic', 1500);
    // B is current before the patient's start: one pass, not two.
    final u = uploader()..sessionStarted(_patient, b);
    u.start(_patient);
    await u.settled();
    expect(server.requests.map((r) => r['sessionId']), [a]);
    expect(fa.existsSync(), isTrue);
    expect(active().map((t) => t.duration), [const Duration(seconds: 5)]);

    server.answerAlways = null;
    clock = clock.add(const Duration(seconds: 5));
    active().single.fire();
    await u.settled();
    expect(server.requests, hasLength(2));
    expect(fa.existsSync(), isFalse);
  });

  test('S10 the logs: ids, states and reason codes only', () {
    // Expected (before the first run): every uploader line of S1 to S11 is
    // "[reports] report <32 hex> " and one of sent, done, "old: deleted",
    // "rejected: <code>", "failed: <code>", or "[strips] strip <32 hex> "
    // and one of uploaded, "old: deleted"; every [outbox] line of S1 is a
    // session's start with its wear id, or "report|strip <32 hex> kept".
    // sent, done, old: deleted, rejected: and failed: are each there; no
    // line carries the patient, a count, a burden or the report's text.
    // Result: as expected, first run and 3 runs after (25 Dec 2026).
    final reports = _allLogs.where((l) => l.startsWith('[reports]')).toList();
    final strips = _allLogs.where((l) => l.startsWith('[strips]')).toList();
    final outbox = _allLogs.where((l) => l.startsWith('[outbox]')).toList();
    final reportShape = RegExp('^\\[reports\\] report $_hex '
        r'(sent|done|old: deleted|rejected: [a-z-]+|failed: [a-z-]+)$');
    final stripShape =
        RegExp('^\\[strips\\] strip $_hex (uploaded|old: deleted)\$');
    final outboxShape = RegExp('^\\[outbox\\] (AI session [0-9]+ started: '
        'wear $_hex|(report|strip) $_hex kept)\$');
    expect(reports, isNotEmpty);
    expect(strips, isNotEmpty);
    expect(outbox, isNotEmpty);
    for (final l in reports) {
      expect(l, matches(reportShape));
    }
    for (final l in strips) {
      expect(l, matches(stripShape));
    }
    for (final l in outbox) {
      expect(l, matches(outboxShape));
    }
    for (final s in ['sent', 'done', 'old: deleted', 'rejected: ', 'failed: ']) {
      expect(reports.any((l) => l.contains(s)), isTrue, reason: s);
    }
    final idPart = RegExp(_hex);
    for (final l in [...reports, ...strips, ...outbox]) {
      final rest = l.replaceAll(idPart, '');
      for (final word in [_patient, 'beats', '0.123', 'rhythm', 'bpm', 'PVC']) {
        expect(rest.contains(word), isFalse, reason: '$word in $l');
      }
    }
  });
}
