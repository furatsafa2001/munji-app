import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:firebase_core/firebase_core.dart' show FirebaseException;
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/ai/ai_input.dart';
import 'package:munji_app/ai/ai_session.dart';
import 'package:munji_app/ai/decision_layer.dart' show Alert, RecordingRequest;
import 'package:munji_app/services/ai_service.dart' show AiReceived;
import 'package:munji_app/services/alert_outbox.dart';
import 'package:munji_app/services/strip_file.dart';
import 'package:munji_app/services/strip_uploader.dart';

// The alert strips' upload (task R2). Storage and Firestore are a fake
// backend, the clock and the timers are fakes, the files are real, in a
// temp folder. Each test says what it expects, written before its first
// run, and what the run gave.

const _patient = 'patient1';
const _other = 'patient2';
const _eventId = '0123456789abcdef0123456789abcdef';
const _fixtureStart = 1798200000000;
const _fixturePath =
    '../munji-backend2/functions/test/fixtures/strip_v2_fixture.ecg';

/// Every log line of U1 to U11, for U12.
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

/// What the server does with the next uploads that go through.
enum _Server { accepts, rejects, slow }

/// Storage (with the rules' "no second upload") and Firestore, and the
/// server's check, in memory.
class _Backend implements StripBackend {
  /// Every put asked for, refused or not.
  final puts =
      <({String path, String contentType, Map<String, String> meta})>[];
  final objects = <String, Uint8List>{};
  final docs = <String>{};
  int failures = 0; // puts that fail (network) before one goes through
  _Server server = _Server.accepts;

  /// Whether the strip's file was still there when its document was
  /// looked for (U6).
  final fileThereWhenDocChecked = <bool>[];
  File? watched;

  static String docOf(String objectPath) {
    final m = RegExp(r'^patients/([^/]+)/recordings/([^/]+)\.ecg$')
        .firstMatch(objectPath)!;
    return 'users/${m[1]}/recordings/${m[2]}';
  }

  @override
  Future<void> put(
    String path,
    Uint8List bytes, {
    required String contentType,
    required Map<String, String> customMetadata,
  }) async {
    puts.add((path: path, contentType: contentType, meta: customMetadata));
    if (failures > 0) {
      failures--;
      throw FirebaseException(plugin: 'firebase_storage', code: 'unavailable');
    }
    if (objects.containsKey(path)) {
      throw FirebaseException(plugin: 'firebase_storage', code: 'unauthorized');
    }
    switch (server) {
      case _Server.accepts:
        objects[path] = bytes;
        docs.add(docOf(path));
      case _Server.rejects:
        break; // landed, found invalid, deleted
      case _Server.slow:
        objects[path] = bytes; // no document yet
    }
  }

  @override
  Future<bool> documentAppears(String path, Duration limit) async {
    expect(limit, const Duration(seconds: 30));
    if (watched != null) fileThereWhenDocChecked.add(watched!.existsSync());
    return docs.contains(path);
  }

  @override
  Future<bool> documentExists(String path) async => docs.contains(path);

  @override
  Future<bool> objectExists(String path) async => objects.containsKey(path);
}

/// The fixture's samples, as counts: null where missing.
List<int?> _fixtureCounts() => [
  for (var i = 0; i < 1000; i++)
    if (i < 400)
      (i * 37) % 2001 - 1000
    else if (i < 450)
      null
    else if (i < 500)
      5 * (i - 450)
    else if (i == 500)
      -32768 // a real -32768: written -32767
    else if (i == 501)
      32767
    else if (i < 600)
      -(i % 100)
    else if (i < 650)
      null
    else if (i < 950)
      (i * 13) % 501 - 250
    else
      null,
];

List<int> _fixtureFlags() => [
  for (var i = 0; i < 1000; i++)
    if (i < 400)
      0
    else if (i < 450)
      2
    else if (i < 500)
      1
    else if (i < 502)
      0
    else if (i < 600)
      -1
    else if (i < 650)
      3
    else if (i < 950)
      0
    else
      4,
];

Float64List _mvOf(List<int?> counts) => Float64List.fromList([
  for (final c in counts) c == null ? double.nan : c * AiInput.mvPerCount,
]);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tmp;
  late DirOutboxFiles files;
  late _Backend backend;
  late List<_Timer> timers;
  late DateTime clock;
  late List<String> logs;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('strip_upload_test');
    files = DirOutboxFiles(root: () async => tmp);
    backend = _Backend();
    timers = [];
    clock = DateTime.fromMillisecondsSinceEpoch(_fixtureStart + 60000);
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

  StripUploader uploader() {
    final u = StripUploader(
      backend: backend,
      files: files,
      now: () => clock,
      timer: (d, f) {
        final t = _Timer(d, f);
        timers.add(t);
        return t;
      },
    );
    addTearDown(u.stop);
    return u;
  }

  /// Saved by the outbox's own code, as the app saves it. Returns its file.
  Future<File> saveStrip({
    String patient = _patient,
    String? id,
    String? eventId = _eventId,
    String reason = 'VF/VT',
    int wall = _fixtureStart,
    List<int?>? counts,
    Float64List? mv,
    Int8List? flags,
    bool complete = false,
  }) async {
    final c = counts ?? _fixtureCounts();
    final m = mv ?? _mvOf(c);
    final f = flags ?? Int8List.fromList(_fixtureFlags());
    final stripId = id ?? newOutboxId();
    await files.saveStrip(
      patient,
      stripId,
      AiStripOut(
        RecordingRequest(1000, 970, 1030, reason),
        m,
        f,
        firstSample: 242500,
        complete: complete,
        serviceT: 970,
      ),
      DateTime.fromMillisecondsSinceEpoch(wall),
      eventId: eventId,
    );
    return File('${(await files.dirOf(patient)).path}/strip_$stripId.json');
  }

  String idOf(File f) =>
      RegExp(r'strip_([0-9a-f]{32})\.json$').firstMatch(f.path)![1]!;

  String pathOf(File f, [String patient = _patient]) =>
      'patients/$patient/recordings/${idOf(f)}.ecg';

  test('U1 the writer makes the fixture, byte for byte', () async {
    // Expected (before the first run): the strip saved by
    // DirOutboxFiles.saveStrip (wall 1798200000000, complete false) and
    // read back gives exactly the 3,032 bytes of strip_v2_fixture.ecg.
    // Result: as expected, first run and 3 runs after (25 Dec 2026).
    final f = await saveStrip();
    final saved = jsonDecode(await f.readAsString()) as Map<String, Object?>;
    final w = StripFile.fromSaved(saved);
    expect(w, isA<StripBytes>());
    final bytes = (w as StripBytes).bytes;
    final fixture = File(_fixturePath).readAsBytesSync();
    expect(fixture, hasLength(3032));
    expect(bytes, hasLength(3032));
    expect(bytes, orderedEquals(fixture));
  });

  test('U2 every count through mV and back', () {
    // Expected (before the first run): 0 mismatches for -32767 to 32767; a
    // present -32768 comes back -32767, in countOf and in the file.
    // Result: as expected, first run and 3 runs after (25 Dec 2026).
    var mismatches = 0;
    for (var c = -32767; c <= 32767; c++) {
      if (StripFile.countOf(c * AiInput.mvPerCount) != c) mismatches++;
    }
    expect(mismatches, 0);
    expect(StripFile.countOf(-32768 * AiInput.mvPerCount), -32767);

    final w = StripFile.write(
      mv: Float64List.fromList([-32768 * AiInput.mvPerCount]),
      flags: Int8List.fromList([0]),
      startedAtMs: _fixtureStart,
      complete: true,
    );
    final b = (w as StripBytes).bytes;
    expect(ByteData.sublistView(b).getInt16(32, Endian.little), -32767);
  });

  test('U3 each refusal: no bytes, no upload, the file unchanged', () async {
    // Expected (before the first run): each case gives its reason code and
    // no bytes; after a full pass of the uploader, no put at all and every
    // file byte for byte as before.
    //   no sample                              bad-sample-count
    //   15,001 samples                         bad-sample-count
    //   mv and flags of different lengths      bad-length
    //   a flag of 5, and one of -2             bad-flag
    //   NaN with flag -1, 0, 1                 bad-missing
    //   a number with flag 2, 3, 4             bad-missing
    //   32768 counts, -32769 counts, infinity  bad-range
    // Result: as expected, first run and 3 runs after (25 Dec 2026).
    Future<File> one(List<double> mv, List<int> flags) => saveStrip(
      mv: Float64List.fromList(mv),
      flags: Int8List.fromList(flags),
    );
    const nan = double.nan;
    final cases = <(Future<File>, String)>[
      (one([], []), 'bad-sample-count'),
      (one(List.filled(15001, 0.0), List.filled(15001, 0)), 'bad-sample-count'),
      (one([0.0, 0.0], [0]), 'bad-length'),
      (one([0.0], [5]), 'bad-flag'),
      (one([0.0], [-2]), 'bad-flag'),
      for (final f in [-1, 0, 1]) (one([nan], [f]), 'bad-missing'),
      for (final f in [2, 3, 4]) (one([0.0], [f]), 'bad-missing'),
      (one([32768 * AiInput.mvPerCount], [0]), 'bad-range'),
      (one([-32769 * AiInput.mvPerCount], [0]), 'bad-range'),
      (one([double.infinity], [0]), 'bad-range'),
    ];
    final saved = <(File, Uint8List, String)>[];
    for (final (file, reason) in cases) {
      final f = await file;
      saved.add((f, await f.readAsBytes(), reason));
    }
    for (final (f, _, reason) in saved) {
      final w = StripFile.fromSaved(
        jsonDecode(await f.readAsString()) as Map<String, Object?>,
      );
      expect(w, isA<StripRefused>());
      expect((w as StripRefused).reason, reason, reason: f.path);
    }

    final u = uploader()..start(_patient);
    await u.settled();
    expect(backend.puts, isEmpty);
    for (final (f, before, _) in saved) {
      expect(await f.readAsBytes(), orderedEquals(before));
    }
  });

  test('U4 one upload: path, content type and metadata', () async {
    // Expected (before the first run): one put, at
    // patients/patient1/recordings/<id>.ecg, contentType
    // application/octet-stream, customMetadata exactly kind event, the
    // eventId, alertKind VF/VT, tier emergent, modelVersion aiModelVersion;
    // the file deleted once the document is there.
    // Result: as expected, first run and 3 runs after (25 Dec 2026).
    final f = await saveStrip();
    final u = uploader()..start(_patient);
    await u.settled();
    expect(backend.puts, hasLength(1));
    final p = backend.puts.single;
    expect(p.path, pathOf(f));
    expect(p.contentType, 'application/octet-stream');
    expect(p.meta, {
      'kind': 'event',
      'eventId': _eventId,
      'alertKind': 'VF/VT',
      'tier': 'emergent',
      'modelVersion': aiModelVersion,
    });
    expect(
      backend.objects[p.path],
      orderedEquals(File(_fixturePath).readAsBytesSync()),
    );
    expect(f.existsSync(), isFalse);
  });

  test('U5 no eventId, and a report: untouched', () async {
    // Expected (before the first run): a full pass puts nothing; the strip
    // with no eventId (reason example:PVC) and the report file are byte for
    // byte as before.
    // Result: as expected, first run and 3 runs after (25 Dec 2026).
    final strip = await saveStrip(eventId: null, reason: 'example:PVC');
    await files.saveReport(
      _patient,
      newOutboxId(),
      AiReportOut('periodic', 1000, '{"beats":1}', serviceT: 1000),
      DateTime.fromMillisecondsSinceEpoch(_fixtureStart),
    );
    final dir = await files.dirOf(_patient);
    final report = dir.listSync().whereType<File>().singleWhere(
      (f) => f.path.contains('report_'),
    );
    final before = {
      strip.path: await strip.readAsBytes(),
      report.path: await report.readAsBytes(),
    };

    final u = uploader()..start(_patient);
    await u.settled();
    u.stripSaved(_patient);
    await u.settled();
    expect(backend.puts, isEmpty);
    expect(timers, isEmpty);
    for (final e in before.entries) {
      expect(await File(e.key).readAsBytes(), orderedEquals(e.value));
    }
  });

  test('U6 a failed upload, then through', () async {
    // Expected (before the first run): the first put fails; a wait of 5 s
    // is asked for and the file is still there; when it ends, a second put
    // to the same path goes through; the file was there when the document
    // was looked for, and is deleted after.
    // Result: as expected, first run and 3 runs after (25 Dec 2026).
    final f = await saveStrip();
    backend.watched = f;
    backend.failures = 1;
    final u = uploader()..start(_patient);
    await u.settled();
    expect(backend.puts, hasLength(1));
    expect(timers.map((t) => t.duration), [const Duration(seconds: 5)]);
    expect(u.retryPending, isTrue);
    expect(f.existsSync(), isTrue);

    timers.single.fire();
    await u.settled();
    expect(backend.puts.map((p) => p.path), [pathOf(f), pathOf(f)]);
    expect(backend.fileThereWhenDocChecked, [true]);
    expect(f.existsSync(), isFalse);
    expect(u.retryPending, isFalse);
  });

  test('U7 refused, the object and the document there: done', () async {
    // Expected (before the first run): one put, refused (an earlier upload
    // went through); the file deleted; no put on the next pass.
    // Result: as expected, first run and 3 runs after (25 Dec 2026).
    final f = await saveStrip();
    backend.objects[pathOf(f)] = Uint8List(1);
    backend.docs.add(_Backend.docOf(pathOf(f)));
    final u = uploader()..start(_patient);
    await u.settled();
    expect(backend.puts, hasLength(1));
    expect(f.existsSync(), isFalse);
    u.stripSaved(_patient);
    await u.settled();
    expect(backend.puts, hasLength(1));
    expect(timers, isEmpty);
  });

  test(
    'U7b still checking: the document looked for again, no new upload',
    () async {
      // Expected (before the first run): one put; no document within 30 s,
      // the object there: the file kept and a next pass asked for (5 s);
      // the document then appears; at the next pass no put, the file deleted.
      // Result: as expected, first run and 3 runs after (25 Dec 2026).
      final f = await saveStrip();
      backend.server = _Server.slow;
      final u = uploader()..start(_patient);
      await u.settled();
      expect(backend.puts, hasLength(1));
      expect(f.existsSync(), isTrue);
      expect(timers.map((t) => t.duration), [const Duration(seconds: 5)]);

      backend.docs.add(_Backend.docOf(pathOf(f)));
      timers.single.fire();
      await u.settled();
      expect(backend.puts, hasLength(1));
      expect(f.existsSync(), isFalse);
    },
  );

  test('U8 rejected: kept, marked, never tried again', () async {
    // Expected (before the first run): one put; no document and the object
    // gone: the file kept, with uploadState rejected and the rest as
    // before; no put on the next pass, after stop() and start(), nor from a
    // new uploader.
    // Result: as expected, first run and 3 runs after (25 Dec 2026).
    final f = await saveStrip();
    final before = jsonDecode(await f.readAsString()) as Map<String, Object?>;
    backend.server = _Server.rejects;
    final u = uploader()..start(_patient);
    await u.settled();
    expect(backend.puts, hasLength(1));
    expect(f.existsSync(), isTrue);
    final after = jsonDecode(await f.readAsString()) as Map<String, Object?>;
    expect(after, {...before, 'uploadState': 'rejected'});
    expect(timers, isEmpty);

    u.stripSaved(_patient);
    await u.settled();
    u
      ..stop()
      ..start(_patient);
    await u.settled();
    final fresh = uploader()..start(_patient);
    await fresh.settled();
    expect(backend.puts, hasLength(1));
  });

  test('U9 too old: 90 days less an hour', () async {
    // Expected (before the first run): the strip 90 d - 1 h + 1 min old is
    // deleted with no upload; the one 90 d - 1 h - 1 min old is uploaded.
    // Result: as expected, first run and 3 runs after (25 Dec 2026).
    const limit = Duration(days: 90, hours: -1);
    final now = clock.millisecondsSinceEpoch;
    final old = await saveStrip(
      wall: now - (limit + const Duration(minutes: 1)).inMilliseconds,
    );
    final young = await saveStrip(
      wall: now - (limit - const Duration(minutes: 1)).inMilliseconds,
    );
    final u = uploader()..start(_patient);
    await u.settled();
    expect(old.existsSync(), isFalse);
    expect(young.existsSync(), isFalse);
    expect(backend.puts.map((p) => p.path), [pathOf(young)]);
  });

  test('U10 stop() during a wait; another patient untouched', () async {
    // Expected (before the first run): the first put fails and a wait
    // starts; after stop() the wait is cancelled, and neither its end, a
    // saved strip nor the app coming back makes a put; patient2's strip is
    // never put and is byte for byte as before.
    // Result: as expected, first run and 3 runs after (25 Dec 2026).
    final mine = await saveStrip();
    final theirs = await saveStrip(patient: _other);
    final theirBytes = await theirs.readAsBytes();
    backend.failures = 1;
    final u = uploader()..start(_patient);
    await u.settled();
    expect(backend.puts, hasLength(1));
    expect(u.retryPending, isTrue);

    u.stop();
    expect(u.retryPending, isFalse);
    timers.single.fire();
    u
      ..stripSaved(_patient)
      ..didChangeAppLifecycleState(AppLifecycleState.resumed);
    await u.settled();
    expect(backend.puts, hasLength(1));
    expect(backend.puts.single.path, pathOf(mine));
    expect(backend.puts.where((p) => p.path.contains(_other)), isEmpty);
    expect(await theirs.readAsBytes(), orderedEquals(theirBytes));
  });

  test('U11 the outbox saves the strip with its alert, then tells', () async {
    // Expected (before the first run): an alert with save_ecg, then its
    // strip: one strip file naming that alert's eventId; the uploader told
    // once, for patient1, after the file was there.
    // Result: as expected, first run and 3 runs after (25 Dec 2026).
    final told = <(String, bool)>[];
    final store = _Store();
    final outputs = StreamController<AiReceived>();
    final o = AlertOutbox(
      outputs: () => outputs.stream,
      store: store,
      files: files,
      call: (name, request) async => {'status': 'sent'},
      now: () => clock,
      strips: _Sink((p) async {
        final dir = await files.dirOf(p);
        told.add((
          p,
          dir.listSync().any(
            (f) => f.path.endsWith('.json') && f.path.contains('strip_'),
          ),
        ));
      }),
    )..listen();
    o.start(_patient);
    addTearDown(o.stop);

    final a = Alert(1000, 'VF/VT', 'critical', 'beats', '', {
      'bpm': 210.0,
      'caregiver': 'now',
      'save_ecg': {'start': 970.0, 'end': 1030.0},
    });
    outputs
      ..add(AiReceived(AiAlertOut(a, 1000, serviceT: 1000), clock))
      ..add(
        AiReceived(
          AiStripOut(
            RecordingRequest(1000, 970, 1030, 'VF/VT'),
            Float64List.fromList([0.5]),
            Int8List.fromList([0]),
            firstSample: 242500,
            complete: true,
            serviceT: 970,
          ),
          clock,
        ),
      );

    for (var i = 0; i < 100 && told.isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(told, [(_patient, true)]);
    final eventId = store.ids.single;
    final strip = (await files.dirOf(_patient))
        .listSync()
        .whereType<File>()
        .singleWhere((f) => f.path.contains('strip_'));
    final j = jsonDecode(await strip.readAsString()) as Map<String, Object?>;
    expect(j['eventId'], eventId);
    await outputs.close();
  });

  test('U12 the logs: ids, states and reason codes only', () {
    // Expected (before the first run): every uploader line of U1 to U11 is
    // "[strips] strip <32 hex> " and one of uploaded, expired, rejected,
    // checking, "failed: <code>", "not written: <code>"; each of those
    // states is there at least once; no line carries a number of a
    // sample, a heart rate or a name.
    // Result, first run (25 Dec 2026): failed, on the check below, not on
    // a log: a random strip id held the digits "210". The words are now
    // looked for after the id, which the shape check covers (owner's
    // decision, 25 Dec 2026).
    // Result, after: as expected, in 3 runs out of 3 (25 Dec 2026).
    final mine = _allLogs.where((l) => l.startsWith('[strips]')).toList();
    final shape = RegExp(
      r'^\[strips\] strip [0-9a-f]{32} '
      r'(uploaded|expired|rejected|checking|failed: [a-z-]+|'
      r'not written: [a-z-]+)$',
    );
    expect(mine, isNotEmpty);
    for (final l in mine) {
      expect(l, matches(shape));
    }
    for (final s in [
      'uploaded',
      'expired',
      'rejected',
      'checking',
      'failed: ',
      'not written: ',
    ]) {
      expect(mine.any((l) => l.contains(s)), isTrue, reason: s);
    }
    // What follows the id: the id itself is random hex, checked by shape.
    final idPart = RegExp(r'^\[strips\] strip [0-9a-f]{32} ');
    for (final l in mine) {
      final rest = l.replaceFirst(idPart, '');
      for (final word in [_patient, _other, '210', 'bpm', 'VF/VT']) {
        expect(rest.contains(word), isFalse, reason: '$word in $l');
      }
    }
  });
}

class _Sink implements StripSink {
  _Sink(this.onSaved);
  final Future<void> Function(String patientId) onSaved;
  @override
  void stripSaved(String patientId) => onSaved(patientId);
}

class _Store implements OutboxStore {
  final saved = <OutboxAlert>[];
  final ids = <String>[];

  @override
  Future<List<OutboxAlert>> load(String patientId) async => [
    for (final a in saved)
      if (a.patientId == patientId) a,
  ];

  @override
  Future<void> add(OutboxAlert a) async {
    saved.add(a);
    ids.add(a.eventId);
  }

  @override
  Future<void> remove(String patientId, String eventId) async =>
      saved.removeWhere((a) => a.eventId == eventId);
}
