import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_storage/firebase_storage.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import '../ai/ai_session.dart' show aiModelVersion;
import '../l10n/alert_strings.dart';
import 'alert_outbox.dart' show DirOutboxFiles;
import 'recording_service.dart' show RecordingService;
import 'strip_file.dart';

// The strips' upload (tasks R2 and R3). The outbox keeps each strip as a
// JSON file (DirOutboxFiles.saveStrip); this sends it to the server as an
// .ecg file (strip_file.dart), one at a time, the oldest first. The server
// checks it (onRecordingUploaded) and creates users/<uid>/recordings/<id>.
//
// Two kinds are sent:
// - an alert strip, one that names its alert (eventId): kind `event`; the
//   server links it to its alert (stripId);
// - an example strip (task R3), reason `example:<kind>` with the wear's
//   sessionId: kind `example`, with sessionId and exampleKind, the ECG the
//   doctor reads to confirm the AI's count of that kind.
// Any other strip is left untouched. The reports are ReportUploader's
// (report_uploader.dart), which also deletes the example strips from
// before R3 (no sessionId).
//
// Logs carry the strip's id, its state and a fixed reason code only:
// never a sample, a flag, a heart rate or a name.

/// Storage and Firestore, as the uploader uses them. A fake in the tests.
abstract class StripBackend {
  /// Uploads [bytes] to [path]. Throws FirebaseException (its code) when it
  /// does not go through; `unauthorized` when the rules refuse it.
  Future<void> put(
    String path,
    Uint8List bytes, {
    required String contentType,
    required Map<String, String> customMetadata,
  });

  /// Whether the document at [path] exists within [limit].
  Future<bool> documentAppears(String path, Duration limit);

  /// Whether the document at [path] exists now.
  Future<bool> documentExists(String path);

  /// Whether the object at [path] exists: false on `object-not-found`;
  /// any other error is thrown.
  Future<bool> objectExists(String path);
}

/// [StripBackend] on Firebase. The instances are taken at first use, so
/// building one needs no Firebase.
class FirebaseStripBackend implements StripBackend {
  FirebaseStripBackend({FirebaseStorage? storage, FirebaseFirestore? db})
    : _storageGiven = storage,
      _dbGiven = db;

  final FirebaseStorage? _storageGiven;
  final FirebaseFirestore? _dbGiven;
  FirebaseStorage get _storage => _storageGiven ?? FirebaseStorage.instance;
  FirebaseFirestore get _db => _dbGiven ?? FirebaseFirestore.instance;

  @override
  Future<void> put(
    String path,
    Uint8List bytes, {
    required String contentType,
    required Map<String, String> customMetadata,
  }) => _storage
      .ref(path)
      .putData(
        bytes,
        SettableMetadata(
          contentType: contentType,
          customMetadata: customMetadata,
        ),
      );

  /// As RecordingService.upload waits for its document.
  @override
  Future<bool> documentAppears(String path, Duration limit) async {
    try {
      await _db
          .doc(path)
          .snapshots()
          .firstWhere((s) => s.exists)
          .timeout(limit);
      return true;
    } on TimeoutException {
      return false;
    }
  }

  @override
  Future<bool> documentExists(String path) async =>
      (await _db.doc(path).get()).exists;

  @override
  Future<bool> objectExists(String path) async {
    try {
      await _storage.ref(path).getMetadata();
      return true;
    } on FirebaseException catch (e) {
      if (e.code == 'object-not-found') return false;
      rethrow;
    }
  }
}

/// Told by the outbox that it saved a strip.
abstract interface class StripSink {
  void stripSaved(String patientId);
}

/// What one strip came to, in a pass.
enum _Outcome {
  /// Untouched (neither an alert's nor an example strip, rejected before,
  /// not this patient's, refused by the writer), or done with: uploaded,
  /// expired, rejected.
  next,

  /// Uploaded, the server still checking: its document is looked for again
  /// at the next pass.
  checking,

  /// Did not go through: the same strip again after the wait.
  failed,

  /// Signed out meanwhile: nothing more.
  stopped,
}

/// Sends the signed-in patient's alert and example strips, one at a time,
/// the oldest `wall` first.
class StripUploader with WidgetsBindingObserver implements StripSink {
  StripUploader({
    StripBackend? backend,
    DirOutboxFiles? files,
    DateTime Function()? now,
    Timer Function(Duration, void Function())? timer,
    this.modelVersion = aiModelVersion,
  }) : _backend = backend ?? FirebaseStripBackend(),
       _files = files ?? DirOutboxFiles(),
       _now = now ?? DateTime.now,
       _timer = timer ?? Timer.new;

  static StripUploader instance = StripUploader();

  /// ecgFormat.js RETENTION_DAYS: the server takes an alert strip up to 90
  /// days old. An hour less here: the margin for an upload in flight.
  static const maxAge = Duration(days: 90, hours: -1);

  /// As RecordingService.upload waits for the server's check.
  static const confirmTimeout = RecordingService.confirmTimeout;

  static const firstWait = Duration(seconds: 5);
  static const longestWait = Duration(minutes: 10);

  static final _hexId = RegExp(r'^[0-9a-f]{32}$');

  /// An example strip's reason: `example:<kind>` (DecisionLayer._example).
  static const examplePrefix = 'example:';

  final StripBackend _backend;
  final DirOutboxFiles _files;
  final DateTime Function() _now;
  final Timer Function(Duration, void Function()) _timer;
  final String modelVersion;

  String? _patientId;

  /// One per start(); a pass of an older one stops at its next step.
  int _run = 0;

  /// The run whose pass is going on, if one is.
  int? _passRun;
  bool _again = false;
  Future<void>? _pass;

  Timer? _retry;
  int _waits = 0;

  /// Uploaded, no document yet: the next pass looks for the document, and
  /// does not upload again.
  final _checking = <String>{};

  /// Rejected by the server, in case the file could not say so.
  final _rejected = <String>{};

  /// The signed-in patient, or null.
  String? get patientId => _patientId;

  /// The next pass is waiting on its timer.
  @visibleForTesting
  bool get retryPending => _retry?.isActive ?? false;

  /// Completes when no pass is going on.
  @visibleForTesting
  Future<void> settled() async {
    while (_pass != null) {
      await _pass;
    }
  }

  /// For a signed-in patient: sends what is waiting, at once. Safe to call
  /// on every rebuild.
  void start(String patientId) {
    if (_patientId == patientId) return;
    if (_patientId != null) stop();
    _patientId = patientId;
    _run++;
    _waits = 0;
    WidgetsBinding.instance.addObserver(this);
    _kick();
  }

  /// Signed out: no attempt after this. What is unsent stays on the phone.
  void stop() {
    if (_patientId == null) return;
    _patientId = null;
    _run++;
    WidgetsBinding.instance.removeObserver(this);
    _retry?.cancel();
    _retry = null;
    _checking.clear();
  }

  @override
  void stripSaved(String patientId) {
    if (patientId == _patientId) _kick();
  }

  /// Back in the app: at once.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && _patientId != null) _kick();
  }

  void _kick() {
    _retry?.cancel();
    _retry = null;
    if (_passRun == _run) {
      _again = true;
      return;
    }
    final p = _passes(_run);
    _pass = p;
    p.whenComplete(() {
      if (identical(_pass, p)) _pass = null;
    }).ignore();
  }

  Future<void> _passes(int run) async {
    _passRun = run;
    try {
      do {
        _again = false;
        final uid = _patientId;
        if (uid == null || run != _run) return;
        final retry = await _passOnce(uid, run);
        if (run != _run) return;
        if (!retry) {
          _waits = 0;
        } else if (!_again) {
          // 5 s, doubling, at most 10 min.
          final step = firstWait * (1 << min(_waits, 8));
          final wait = step > longestWait ? longestWait : step;
          _waits++;
          _retry = _timer(wait, () {
            _retry = null;
            if (run == _run) _kick();
          });
        }
      } while (_again && run == _run);
    } finally {
      if (_passRun == run) _passRun = null;
    }
  }

  /// One pass over the patient's strips. True: something to try again.
  Future<bool> _passOnce(String uid, int run) async {
    final List<_Saved> strips;
    try {
      strips = await _read(uid);
    } catch (e) {
      debugPrint('[strips] read failed: ${e.runtimeType}');
      return true;
    }
    strips.sort((a, b) => a.wall.compareTo(b.wall));

    var retry = false;
    for (final s in strips) {
      if (run != _run) return false;
      switch (await _one(s, uid, run)) {
        case _Outcome.next:
          break;
        case _Outcome.checking:
          retry = true;
        case _Outcome.failed:
          return true; // the same strip first, after the wait
        case _Outcome.stopped:
          return false;
      }
    }
    return retry;
  }

  /// The patient's strip files that may be sent: this patient's, named by
  /// their alert or an example strip of a wear, not rejected. The others
  /// (and `.tmp` files, and reports) are left as they are.
  Future<List<_Saved>> _read(String uid) async {
    final dir = await _files.dirOf(uid);
    final out = <_Saved>[];
    await for (final f in dir.list()) {
      if (f is! File) continue;
      final name = f.uri.pathSegments.last;
      if (!name.startsWith('strip_') || !name.endsWith('.json')) continue;
      final Map<String, Object?> j;
      try {
        final d = jsonDecode(await f.readAsString());
        if (d is! Map<String, Object?>) continue;
        j = d;
      } catch (_) {
        continue; // not a strip this can read: untouched
      }
      if (j
          case {
            'id': final String id,
            'patientId': final String patient,
            'wall': final int wall,
          }
          when _hexId.hasMatch(id) &&
              patient == uid &&
              name == 'strip_$id.json' &&
              j['uploadState'] != 'rejected' &&
              !_rejected.contains(id)) {
        final reason = j['request'] is Map
            ? (j['request'] as Map)['reason']
            : null;
        final Map<String, String> meta;
        if (j['eventId'] case final String eventId
            when _hexId.hasMatch(eventId)) {
          final alertKind = reason is String ? reason : null;
          final tier = alertKinds[alertKind]?.tier;
          final tierName = tier == AlertTier.emergent ||
                  tier == AlertTier.urgent
              ? tier!.name
              : null;
          meta = {
            'kind': 'event',
            'eventId': eventId,
            'alertKind': ?alertKind,
            'tier': ?tierName,
            'modelVersion': modelVersion,
          };
        } else if (j['sessionId'] case final String sessionId
            when _hexId.hasMatch(sessionId) &&
                reason is String &&
                reason.startsWith(examplePrefix) &&
                reason.length > examplePrefix.length) {
          meta = {
            'kind': 'example',
            'sessionId': sessionId,
            'exampleKind': reason.substring(examplePrefix.length),
            'modelVersion': modelVersion,
          };
        } else {
          continue;
        }
        out.add(_Saved(f, id, wall, j, meta));
      }
    }
    return out;
  }

  Future<_Outcome> _one(_Saved s, String uid, int run) async {
    final path = 'patients/$uid/recordings/${s.id}.ecg';
    final docPath = 'users/$uid/recordings/${s.id}';

    try {
      if (_checking.contains(s.id)) {
        if (await _backend.documentExists(docPath)) return await _done(s);
        if (run != _run) return _Outcome.stopped;
        return await _backend.objectExists(path)
            ? _Outcome.checking
            : await _rejectedNow(s);
      }

      if (_now().millisecondsSinceEpoch - s.wall > maxAge.inMilliseconds) {
        await s.file.delete();
        debugPrint('[strips] strip ${s.id} expired');
        return _Outcome.next;
      }

      final bytes = switch (StripFile.fromSaved(s.json)) {
        StripBytes(:final bytes) => bytes,
        StripRefused(:final reason) => () {
          debugPrint('[strips] strip ${s.id} not written: $reason');
          return null;
        }(),
      };
      if (bytes == null) return _Outcome.next;

      try {
        await _backend.put(
          path,
          bytes,
          contentType: 'application/octet-stream',
          customMetadata: s.meta,
        );
      } on FirebaseException catch (e) {
        if (e.code != 'unauthorized') rethrow;
        // Refused: perhaps an earlier upload went through (the rules take
        // no second one). Never uploaded again over it.
        if (run != _run) return _Outcome.stopped;
        if (await _backend.documentExists(docPath)) return await _done(s);
        if (await _backend.objectExists(path)) return _checkingNow(s);
        debugPrint('[strips] strip ${s.id} failed: unauthorized');
        return _Outcome.failed;
      }
      if (run != _run) return _Outcome.stopped;

      if (await _backend.documentAppears(docPath, confirmTimeout)) {
        return await _done(s);
      }
      if (run != _run) return _Outcome.stopped;
      return await _backend.objectExists(path)
          ? _checkingNow(s)
          : await _rejectedNow(s);
    } on FirebaseException catch (e) {
      debugPrint('[strips] strip ${s.id} failed: ${_code(e.code)}');
      return _Outcome.failed;
    } catch (e) {
      debugPrint('[strips] strip ${s.id} failed: ${e.runtimeType}');
      return _Outcome.failed;
    }
  }

  /// A Firebase code is a fixed word; anything else is not logged as such.
  static String _code(String c) =>
      RegExp(r'^[a-z-]{1,40}$').hasMatch(c) ? c : 'other';

  Future<_Outcome> _done(_Saved s) async {
    _checking.remove(s.id);
    await s.file.delete();
    debugPrint('[strips] strip ${s.id} uploaded');
    return _Outcome.next;
  }

  _Outcome _checkingNow(_Saved s) {
    _checking.add(s.id);
    debugPrint('[strips] strip ${s.id} checking');
    return _Outcome.checking;
  }

  /// The server deleted it as invalid: a bug. Kept, never tried again.
  Future<_Outcome> _rejectedNow(_Saved s) async {
    _checking.remove(s.id);
    _rejected.add(s.id);
    final tmp = File('${s.file.path}.tmp');
    await tmp.writeAsString(
      jsonEncode({...s.json, 'uploadState': 'rejected'}),
      flush: true,
    );
    await tmp.rename(s.file.path);
    debugPrint('[strips] strip ${s.id} rejected');
    return _Outcome.next;
  }
}

/// A strip file that may be sent.
class _Saved {
  _Saved(this.file, this.id, this.wall, this.json, this.meta);
  final File file;
  final String id;
  final int wall;
  final Map<String, Object?> json;

  /// Its upload's customMetadata: an alert strip's or an example strip's.
  final Map<String, String> meta;
}
