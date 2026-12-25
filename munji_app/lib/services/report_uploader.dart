import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:cloud_functions/cloud_functions.dart';
import 'package:flutter/widgets.dart';

import 'alert_outbox.dart' show DirOutboxFiles;
import 'link_service.dart';

// The AI's report of each wear goes to the server (task R3). The outbox
// keeps one file per wear, report_<sessionId>.json, replaced by each newer
// report of that wear (DirOutboxFiles.saveReport); this sends it with
// `ai_report_save`, which keeps one document per wear,
// users/<uid>/aiReports/<sessionId>, and answers the {kind, atSec} it keeps.
//
// When:
// - `final` and `error`: at once. Once the answer is a final or an error,
//   the file is deleted: the server has the wear's record.
// - `periodic` and `snapshot` of the current wear: when the last send of
//   that wear went through over an hour ago (by the phone's clock), or never
//   did; never the same report twice. The file is kept.
// - A wear that is not the current one (a newer wear started after it, in
//   this run): its last report at once, with no hour's wait; its file is
//   deleted once the answer's atSec is the file's or higher. A lower one
//   keeps the file, tried again as a failure is.
// - A failure: tried again after 5 s, doubling, at most 10 min, as the
//   strips. `invalid-argument`: the file is kept, marked rejected, and never
//   sent again.
//
// At each start(), the files from before this task are deleted, one log
// line each: a report file with no sessionId, and an example strip (reason
// example:<kind>) with no sessionId. An alert strip with no sessionId is
// left as it is: StripUploader sends it.
//
// Logs carry the wear's id, a state and a fixed reason code only: never a
// count, a burden, a sample or a name.

/// `ai_report_save` on the server: the request, and its answer. A fake in
/// the tests.
typedef ReportCall =
    Future<Object?> Function(String name, Map<String, Object> request);

Future<Object?> _callable(String name, Map<String, Object> request) async =>
    (await FirebaseFunctions.instanceFor(
      region: LinkService.region,
    ).httpsCallable(name).call<Object?>(request)).data;

/// Told by the outbox that it saved a report, and that a wear started.
abstract interface class ReportSink {
  void reportSaved(String patientId);

  /// [sessionId] is now [patientId]'s current wear: every other wear of
  /// theirs is over.
  void sessionStarted(String patientId, String sessionId);
}

/// What one report file came to, in a pass.
enum _Outcome {
  /// Sent, deleted, rejected, waiting for its hour, or left alone.
  next,

  /// Did not go through: tried again after the wait.
  failed,

  /// Signed out meanwhile: nothing more.
  stopped,
}

/// Sends the signed-in patient's wear reports.
class ReportUploader with WidgetsBindingObserver implements ReportSink {
  ReportUploader({
    ReportCall? call,
    DirOutboxFiles? files,
    DateTime Function()? now,
    Timer Function(Duration, void Function())? timer,
  }) : _call = call ?? _callable,
       _files = files ?? DirOutboxFiles(),
       _now = now ?? DateTime.now,
       _timer = timer ?? Timer.new;

  static ReportUploader instance = ReportUploader();

  /// A periodic or snapshot report of the current wear: at most one send of
  /// that wear an hour.
  static const sendEvery = Duration(hours: 1);

  /// As the strips (StripUploader).
  static const firstWait = Duration(seconds: 5);
  static const longestWait = Duration(minutes: 10);

  static const _attemptLimit = Duration(seconds: 30);

  static final _hexId = RegExp(r'^[0-9a-f]{32}$');
  static final _reportName = RegExp(r'^report_([0-9a-f]{32})\.json$');
  static final _stripName = RegExp(r'^strip_([0-9a-f]{32})\.json$');

  final ReportCall _call;
  final DirOutboxFiles _files;
  final DateTime Function() _now;
  final Timer Function(Duration, void Function()) _timer;

  String? _patientId;

  /// Each patient's current wear in this run, as the outbox said.
  final _current = <String, String>{};

  /// One per start(); a pass of an older one stops at its next step.
  int _run = 0;
  int? _passRun;
  int? _cleanedRun;
  bool _again = false;
  Future<void>? _pass;

  Timer? _retry;
  int _waits = 0;

  /// Rejected by the server (sessionId, kind, atSec), in case the file could
  /// not say so.
  final _rejected = <String>{};

  /// The signed-in patient, or null.
  String? get patientId => _patientId;

  /// A pass is waiting on its timer (a failure's wait or an hour's end).
  @visibleForTesting
  bool get retryPending => _retry?.isActive ?? false;

  /// Completes when no pass is going on.
  @visibleForTesting
  Future<void> settled() async {
    while (_pass != null) {
      await _pass;
    }
  }

  /// For a signed-in patient: sends what is due, at once. Safe to call on
  /// every rebuild.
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
  }

  @override
  void reportSaved(String patientId) {
    if (patientId == _patientId) _kick();
  }

  @override
  void sessionStarted(String patientId, String sessionId) {
    _current[patientId] = sessionId;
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
        final (:retry, :due) = await _passOnce(uid, run);
        if (run != _run) return;
        if (_again) continue;
        if (retry) {
          // 5 s, doubling, at most 10 min.
          final step = firstWait * (1 << min(_waits, 8));
          final wait = step > longestWait ? longestWait : step;
          _waits++;
          _later(wait, run);
        } else {
          _waits = 0;
          if (due != null) _later(due, run);
        }
      } while (_again && run == _run);
    } finally {
      if (_passRun == run) _passRun = null;
    }
  }

  void _later(Duration wait, int run) {
    _retry = _timer(wait, () {
      _retry = null;
      if (run == _run) _kick();
    });
  }

  /// One pass. retry: something failed; due: the soonest a waiting report
  /// is due.
  Future<({bool retry, Duration? due})> _passOnce(String uid, int run) async {
    final Directory dir;
    try {
      dir = await _files.dirOf(uid);
      if (_cleanedRun != run) {
        await _cleanOld(dir, uid);
        _cleanedRun = run;
      }
    } catch (e) {
      debugPrint('[reports] read failed: ${e.runtimeType}');
      return (retry: true, due: null);
    }

    final List<_Report> reports;
    try {
      reports = await _read(dir, uid);
    } catch (e) {
      debugPrint('[reports] read failed: ${e.runtimeType}');
      return (retry: true, due: null);
    }

    var retry = false;
    Duration? due;
    for (final r in reports) {
      if (run != _run) return (retry: false, due: null);
      final wait = _waitOf(r, uid);
      if (wait == null) continue; // sent already
      if (wait > Duration.zero) {
        if (due == null || wait < due) due = wait;
        continue;
      }
      switch (await _send(r, uid, run)) {
        case _Outcome.next:
          break;
        case _Outcome.failed:
          retry = true;
        case _Outcome.stopped:
          return (retry: false, due: null);
      }
    }
    return (retry: retry, due: due);
  }

  /// Not the wear the outbox said is current: a newer one started.
  bool _over(_Report r, String uid) {
    final current = _current[uid];
    return current != null && current != r.sessionId;
  }

  /// How long until [r] is due: zero for now, null for never (sent).
  Duration? _waitOf(_Report r, String uid) {
    if (_isFinal(r.kind) || _over(r, uid)) return Duration.zero;
    if (r.json['sentKind'] == r.kind && r.json['sentAtSec'] == r.atSec) {
      return null;
    }
    final last = r.json['lastSentAtMs'];
    if (last is! int) return Duration.zero;
    final age = Duration(milliseconds: _now().millisecondsSinceEpoch - last);
    // A clock moved back makes the age unknown, which counts as over.
    if (age.isNegative || age >= sendEvery) return Duration.zero;
    return sendEvery - age;
  }

  static bool _isFinal(Object? kind) => kind == 'final' || kind == 'error';

  static String _key(String sessionId, String kind, num atSec) =>
      '$sessionId $kind $atSec';

  /// The files from before task R3: a report with no sessionId, and an
  /// example strip with no sessionId. Deleted. Anything else is left.
  Future<void> _cleanOld(Directory dir, String uid) async {
    await for (final f in dir.list()) {
      if (f is! File) continue;
      final name = f.uri.pathSegments.last;
      final report = _reportName.firstMatch(name);
      final strip = _stripName.firstMatch(name);
      if (report == null && strip == null) continue;
      final Object? j;
      try {
        j = jsonDecode(await f.readAsString());
      } catch (_) {
        continue; // not a file this can read: untouched
      }
      if (j is! Map || j['sessionId'] is String) continue;
      if (report != null) {
        await f.delete();
        debugPrint('[reports] report ${report[1]} old: deleted');
      } else if (j['request'] case {'reason': final String reason}
          when reason.startsWith('example:')) {
        await f.delete();
        debugPrint('[strips] strip ${strip![1]} old: deleted');
      }
    }
  }

  /// The patient's report files that may be sent: this patient's, of a
  /// wear (sessionId, as their name), not rejected.
  Future<List<_Report>> _read(Directory dir, String uid) async {
    final out = <_Report>[];
    await for (final f in dir.list()) {
      if (f is! File) continue;
      final m = _reportName.firstMatch(f.uri.pathSegments.last);
      if (m == null) continue;
      final Map<String, Object?> j;
      try {
        final d = jsonDecode(await f.readAsString());
        if (d is! Map<String, Object?>) continue;
        j = d;
      } catch (_) {
        continue;
      }
      if (j case {
        'sessionId': final String sessionId,
        'patientId': final String patient,
        'kind': final String kind,
        'atSec': final num atSec,
        'startedAtMs': final int startedAtMs,
        'modelVersion': final String modelVersion,
        'json': final String report,
      } when sessionId == m[1] &&
          _hexId.hasMatch(sessionId) &&
          patient == uid &&
          j['uploadState'] != 'rejected' &&
          !_rejected.contains(_key(sessionId, kind, atSec))) {
        out.add(_Report(f, sessionId, kind, atSec, {
          'sessionId': sessionId,
          'kind': kind,
          'atSec': atSec,
          'startedAtMs': startedAtMs,
          'modelVersion': modelVersion,
          'json': report,
        }, j));
      }
    }
    return out;
  }

  Future<_Outcome> _send(_Report r, String uid, int run) async {
    final Object? answer;
    try {
      answer = await _call('ai_report_save', r.request).timeout(_attemptLimit);
    } on FirebaseFunctionsException catch (e) {
      if (run != _run) return _Outcome.stopped;
      if (e.code == 'invalid-argument') return _rejectedNow(r, _code(e.message));
      debugPrint('[reports] report ${r.sessionId} failed: ${_code(e.code)}');
      return _Outcome.failed;
    } catch (e) {
      debugPrint('[reports] report ${r.sessionId} failed: ${e.runtimeType}');
      return _Outcome.failed;
    }
    if (run != _run) return _Outcome.stopped;

    final (String, num)? stored = switch (answer) {
      {'kind': final String kind, 'atSec': final num atSec} => (kind, atSec),
      _ => null,
    };
    if (stored == null) {
      debugPrint('[reports] report ${r.sessionId} failed: bad-answer');
      return _Outcome.failed;
    }
    final (kind, atSec) = stored;
    final over = _over(r, uid);

    // Under the file's lock, on what the file holds now: the outbox may have
    // put a newer report of this wear in it meanwhile.
    return DirOutboxFiles.locked(r.file.path, () async {
      final now = await _readFile(r.file);
      if (now == null) return _Outcome.next; // gone meanwhile
      final nowAt = now['atSec'];
      if (_isFinal(kind) ||
          (over && nowAt is num && atSec >= nowAt)) {
        await r.file.delete();
        debugPrint('[reports] report ${r.sessionId} done');
        return _Outcome.next;
      }
      await _rewrite(r.file, {
        ...now,
        'lastSentAtMs': _now().millisecondsSinceEpoch,
        'sentKind': r.kind,
        'sentAtSec': r.atSec,
      });
      if (over || _isFinal(r.kind)) {
        // The server keeps less than this file: the same again, as a
        // failure.
        debugPrint('[reports] report ${r.sessionId} failed: behind');
        return _Outcome.failed;
      }
      debugPrint('[reports] report ${r.sessionId} sent');
      return _Outcome.next;
    });
  }

  /// The server found it invalid: a bug. Kept, marked, never sent again.
  Future<_Outcome> _rejectedNow(_Report r, String reason) async {
    _rejected.add(_key(r.sessionId, r.kind, r.atSec));
    await DirOutboxFiles.locked(r.file.path, () async {
      final now = await _readFile(r.file);
      // A newer report of the wear came meanwhile: it may be sent.
      if (now == null || now['kind'] != r.kind || now['atSec'] != r.atSec) {
        return;
      }
      await _rewrite(r.file, {...now, 'uploadState': 'rejected'});
    });
    debugPrint('[reports] report ${r.sessionId} rejected: $reason');
    return _Outcome.next;
  }

  static Future<Map<String, Object?>?> _readFile(File f) async {
    try {
      if (!await f.exists()) return null;
      final d = jsonDecode(await f.readAsString());
      return d is Map<String, Object?> ? d : null;
    } catch (_) {
      return null;
    }
  }

  static Future<void> _rewrite(File f, Map<String, Object?> j) async {
    final tmp = File('${f.path}.tmp');
    await tmp.writeAsString(jsonEncode(j), flush: true);
    await tmp.rename(f.path);
  }

  /// A server's code or reason is a fixed word; anything else is not logged
  /// as such.
  static String _code(String? c) =>
      c != null && RegExp(r'^[a-z-]{1,40}$').hasMatch(c) ? c : 'other';
}

/// A report file that may be sent.
class _Report {
  _Report(
    this.file,
    this.sessionId,
    this.kind,
    this.atSec,
    this.request,
    this.json,
  );
  final File file;
  final String sessionId;
  final String kind;
  final num atSec;

  /// What `ai_report_save` receives: the file's fields, as they are.
  final Map<String, Object> request;
  final Map<String, Object?> json;
}
