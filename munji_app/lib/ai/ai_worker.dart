import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart' show rootBundle;

import 'ai_session.dart';
import 'ai_signal.dart' show AiModels;
import 'decision_layer.dart' show Alert, checkPatchAudience;
import 'beat_segmenter.dart';
import 'quality_gate.dart';
import 'rhythm_net.dart';
import 'shockable_net.dart';
import 'template_comparator.dart';
import 'vfvt_namer.dart';
import 'wide_baseline.dart';

/// The worker failed to start, or ended: the worker's message.
class AiWorkerError implements Exception {
  const AiWorkerError(this.message);

  final String message;

  @override
  String toString() => 'AiWorkerError: $message';
}

/// The AI's models as bytes (L2a): the six .tflite models and the VF/VT
/// namer's JSON. Read on the main isolate ([fromAssets]: rootBundle works
/// only there), built where they run ([build]: each model's fromBuffer,
/// the namer's fromJson).
class AiModelBytes {
  const AiModelBytes({
    required this.gate,
    required this.beat,
    required this.shockable,
    required this.rhythm,
    required this.wide,
    required this.comparator,
    required this.namer,
  });

  final Uint8List gate;
  final Uint8List beat;
  final Uint8List shockable;
  final Uint8List rhythm;
  final Uint8List wide;
  final Uint8List comparator;

  /// The namer's JSON text.
  final String namer;

  /// The app's assets, as each model's fromAsset reads them.
  static Future<AiModelBytes> fromAssets() async {
    Future<Uint8List> bytes(String asset) async {
      final data = await rootBundle.load(asset);
      return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    }

    return AiModelBytes(
      gate: await bytes(QualityGate.asset),
      beat: await bytes(BeatSegmenter.asset),
      shockable: await bytes(ShockableNet.asset),
      rhythm: await bytes(RhythmNet.asset),
      wide: await bytes(WideBaseline.asset),
      comparator: await bytes(TemplateComparator.asset),
      namer: await rootBundle.loadString(VfvtNamer.asset),
    );
  }

  /// The models built from these bytes. A model that does not build: an
  /// [AiWorkerError] naming it, the ones built before it closed.
  AiBuiltModels build() {
    final closers = <void Function()>[];
    T make<T>(String name, T Function() build, void Function(T) close) {
      try {
        final m = build();
        closers.add(() => close(m));
        return m;
      } catch (e) {
        for (final c in closers) {
          c();
        }
        throw AiWorkerError('the $name model did not build: $e');
      }
    }

    final gate = make('gate', () => QualityGate.fromBuffer(this.gate), (m) {
      m.close();
    });
    final beat = make('beat', () => BeatSegmenter.fromBuffer(this.beat), (m) {
      m.close();
    });
    final shockable = make(
      'shockable',
      () => ShockableNet.fromBuffer(this.shockable),
      (m) => m.close(),
    );
    final rhythm = make(
      'rhythm',
      () => RhythmNet.fromBuffer(this.rhythm),
      (m) => m.close(),
    );
    final wide = make(
      'wide',
      () => WideBaseline.fromBuffer(this.wide),
      (m) => m.close(),
    );
    final comparator = make(
      'comparator',
      () => TemplateComparator.fromBuffer(this.comparator),
      (m) => m.close(),
    );
    final namer = make(
      'namer',
      () => VfvtNamer.fromJson(jsonDecode(this.namer) as Map<String, dynamic>),
      (_) {},
    );
    return AiBuiltModels._((
      gate: gate.run,
      beat: beat.run,
      shockable: shockable.run,
      rhythm: rhythm.run,
      pVt: namer.pVt,
      wide: wide.run,
      comparator: comparator.run,
    ), closers);
  }
}

/// The models built from [AiModelBytes], as [AiSession] runs them.
final class AiBuiltModels {
  AiBuiltModels._(this.models, this._closers);

  final AiModels models;
  final List<void Function()> _closers;

  /// Closes each model (their interpreters).
  void close() {
    for (final c in _closers) {
      c();
    }
    _closers.clear();
  }
}

/// A fault for the tests (L2b, [AiWorkerClient.injectFault]): what the
/// worker does at an event with t at or after the fault's fromT. Honoured
/// only with asserts on, so a release build never has one.
enum AiFault {
  /// The next model call throws StateError('injected fault'), inside the
  /// session's tick: the real path of a failure mid-tick.
  exception,

  /// The batch that holds such an event loops forever.
  hang,

  /// The worker kills its own isolate.
  die,
}

/// The loop guard's answer to a failure.
enum AiRestartDecision { restart, stop }

/// The loop guard (L2b, decision 2 of the design): on each failure, at its
/// service time t, restart, unless it is the third failure within the last
/// 10 minutes (the window (t - 600, t]): then stop monitoring.
class AiRestartGuard {
  /// The failures in the window that stop monitoring.
  static const int maxFailures = 3;

  /// The window, in seconds.
  static const double windowSec = 600.0;

  final List<double> _times = [];

  AiRestartDecision onFailure(double t) {
    _times.add(t);
    _times.removeWhere((x) => x <= t - windowSec);
    return _times.length >= maxFailures
        ? AiRestartDecision.stop
        : AiRestartDecision.restart;
  }
}

/// The AI in its own isolate, on the main isolate's side (L2a), and its
/// supervisor (L2b): sessions of [AiSession] in a worker isolate, fed
/// batches of events; the outputs come back on [outputs], in the order the
/// worker sent them, each session's after its [AiSessionStart].
///
/// A fault in the app's own software (an exception, a model that fails, a
/// worker that hangs or ends; never a signal problem) ends the session,
/// with an [AiSessionFailed], and starts a new one (decision 2 of the
/// design): a new AiSession, so a new timeline, signal, AiCalls and
/// DecisionLayer, its times from 0. At a failure, in this order (any alert
/// the failing event made comes before it, sent the moment it was made,
/// L2b.1):
///
/// 1. [AiSessionFailed] (from the worker after a caught error, its pending
///    strips and an [AiReportOut] 'error' after it, best effort; made here
///    after a hang, [AiSessionFailed.cause] 'no_response', or an end,
///    'worker_ended', with no report: the last periodic or snapshot report
///    is what is kept);
/// 2. the loop guard ([AiRestartGuard]) on the failure's t: the third
///    failure within 10 minutes is a monitoring_stopped notice
///    ([AiNoticeOut]), the worker ends and [outputs] closes; after that
///    [send] and [snapshot] do nothing and [stop] completes at once. Else a
///    monitoring_restart notice, then
/// 3. a new session: after a caught error, in the same worker; after a hang
///    or an end, in a new worker from the kept bytes (a hung isolate killed
///    first, Isolate.kill, immediate); events sent while a new worker starts
///    are dropped. The new session first gets the last link event
///    (connected or disconnected), status byte and lead byte this client
///    was sent, at the failure's t, so its timeline knows the link, the
///    patch's state and the leads.
///
/// The watchdog: a batch the worker has not acked within the watchdog
/// (wall time, checked every second) is a 'no_response' failure.
///
/// Every message of a worker (its outputs, acks, errors and exit) comes on
/// one port, so their order holds.
class AiWorkerClient {
  AiWorkerClient._(this._bytes, this._watchdog);

  /// The monitoring_restart notice's detail.
  static const String restartDetail =
      'AI monitoring stopped for a moment and restarts; it is back within a '
      'minute';

  /// The monitoring_stopped notice's detail.
  static const String stoppedDetail = 'AI monitoring has stopped; open the app';

  static int _running = 0;

  /// Worker isolates started and not ended yet (for the tests).
  static int get running => _running;

  /// Spawns the worker and sends it the models' bytes
  /// (TransferableTypedData); the worker builds them, then answers ready.
  /// A model that does not build: an [AiWorkerError] with the worker's
  /// message, once its isolate has ended. [watchdog]: how long a batch may
  /// wait for its ack.
  static Future<AiWorkerClient> start(
    AiModelBytes bytes, {
    Duration watchdog = const Duration(seconds: 10),
  }) async {
    final client = AiWorkerClient._(bytes, watchdog);
    client._worker = await client._spawn();
    client._timer = Timer.periodic(
      const Duration(seconds: 1),
      (_) => client._watch(),
    );
    return client;
  }

  final AiModelBytes _bytes;
  final Duration _watchdog;
  final AiRestartGuard _guard = AiRestartGuard();
  final StreamController<AiOutput> _outputs = StreamController();
  final Stopwatch _wall = Stopwatch()..start();
  final List<Completer<void>> _idle = [];
  final Map<int, List<AiEvent>> _resent = {};
  _Worker? _worker;
  Timer? _timer;
  int _session = 0; // the session last started
  bool _started = false; // session 1 has started
  bool _restarting = false; // from a failure to the new session's start
  bool _ending = false; // the loop guard stopped monitoring
  bool _closed = false;
  Completer<void>? _stop;
  ({double t, String cause})? _failure; // a caught error, until 'dropped'
  AiEvent? _link;
  int? _status;
  int? _lead;
  double? _lastT;

  /// The outputs, in order; it closes when monitoring ends (the last worker
  /// has ended).
  Stream<AiOutput> get outputs => _outputs.stream;

  /// The events re-sent at the start of each session after a failure, by
  /// session (for the tests).
  @visibleForTesting
  Map<int, List<AiEvent>> get resent => Map.unmodifiable(_resent);

  /// Told of each batch's time from sent to acked (wall time; for the
  /// tests, L3).
  @visibleForTesting
  void Function(Duration sentToAck)? onAck;

  /// A batch of events, in order. Dropped while a new worker starts; after
  /// the loop guard stopped monitoring, nothing.
  void send(List<AiEvent> events) {
    if (_ending || _closed) return;
    if (_stop != null) throw StateError('the AI worker is stopping');
    if (events.isEmpty) return;
    for (final e in events) {
      switch (e.kind) {
        case AiEventKind.connected || AiEventKind.disconnected:
          _link = e;
        case AiEventKind.status:
          _status = e.value as int;
        case AiEventKind.lead:
          _lead = e.value as int;
        case AiEventKind.packet || AiEventKind.clock:
      }
    }
    _lastT = events.last.t;
    final w = _live;
    if (w == null) return; // a new worker is starting
    _begin(w, events.first.t);
    _batch(w, events);
  }

  /// Asks for a report now ([AiSession.snapshot]).
  void snapshot() {
    if (_ending || _closed) return;
    if (_stop != null) throw StateError('the AI worker is stopping');
    final w = _live;
    if (w == null) return;
    _begin(w, _lastT ?? 0.0);
    w.commands!.send('snapshot');
  }

  /// Completes when every batch sent so far has been acked or dropped, and
  /// no restart is under way (or monitoring has ended).
  Future<void> idle() {
    if (_isIdle) return Future.value();
    final c = Completer<void>();
    _idle.add(c);
    return c.future;
  }

  /// The end of the wear ([AiSession.stop]), once [idle]: completes when
  /// the final report has come (or the session failed in it); then the
  /// worker closes its models and its isolate ends, and [outputs] closes.
  /// After the loop guard stopped monitoring, at once.
  Future<void> stop() {
    final stop = _stop;
    if (stop != null) return stop.future;
    final c = _stop = Completer<void>();
    if (_ending || _closed) {
      c.complete();
      return c.future;
    }
    idle().then((_) {
      final w = _live;
      if (_ending || _closed || w == null) {
        if (!c.isCompleted) c.complete();
        return;
      }
      _begin(w, _lastT ?? 0.0);
      w.stopSent = true;
      // the watchdog covers the stop too
      w.pending.add((id: -1, lastT: _lastT ?? 0.0, sent: _us));
      w.commands!.send('stop');
    });
    return c.future;
  }

  /// Injects [fault] in the worker for the tests (see [AiFault]): at the
  /// first event with t >= [fromT], once or every time.
  @visibleForTesting
  void injectFault(AiFault fault, {required double fromT, bool once = true}) {
    _live?.commands!.send(('fault', fault.index, fromT, once));
  }

  int get _us => _wall.elapsedMicroseconds;

  _Worker? get _live {
    final w = _worker;
    return w == null || w.dead || w.commands == null ? null : w;
  }

  bool get _isIdle =>
      _closed ||
      _ending ||
      (!_restarting && (_worker == null || _worker!.pending.isEmpty));

  void _checkIdle() {
    if (!_isIdle) return;
    for (final c in _idle) {
      c.complete();
    }
    _idle.clear();
  }

  void _emit(AiOutput o) {
    if (!_closed) _outputs.add(o);
  }

  /// Session 1 starts at the first event (or snapshot or stop: at 0 when
  /// no event came).
  void _begin(_Worker w, double t) {
    if (_started) return;
    _started = true;
    _session = 1;
    w.commands!.send(('restart', 1, t));
  }

  void _batch(_Worker w, List<AiEvent> events) {
    final id = w.nextBatch++;
    w.pending.add((id: id, lastT: events.last.t, sent: _us));
    w.commands!.send(('batch', id, events));
  }

  Future<_Worker> _spawn() async {
    final w = _Worker();
    final port = w.port = RawReceivePort(
      (Object? m) => _handle(w, m),
      'AiWorker',
    );
    try {
      w.isolate = await Isolate.spawn(
        _workerMain,
        (
          port.sendPort,
          [
            for (final b in [
              _bytes.gate,
              _bytes.beat,
              _bytes.shockable,
              _bytes.rhythm,
              _bytes.wide,
              _bytes.comparator,
            ])
              TransferableTypedData.fromList([b]),
          ],
          _bytes.namer,
        ),
        onError: port.sendPort,
        onExit: port.sendPort,
        debugName: 'AiWorker',
      );
    } catch (_) {
      port.close();
      rethrow;
    }
    _running++;
    w.commands = await w.ready.future;
    return w;
  }

  void _handle(_Worker w, Object? m) {
    if (m == null) return _exited(w); // onExit
    if (w.dead) return; // a worker given up: only its exit counts
    switch (m) {
      case AiSessionFailed():
        _emit(m);
        if (!w.stopSent && !_ending) {
          _restarting = true;
          _failure = (t: m.t, cause: m.cause);
        }
      case AiOutput():
        _emit(m);
      case ('ready', SendPort commands):
        w.ready.complete(commands);
      case ('failed', String message): // the models did not build
        w.error = message;
      case ('ack', int id):
        final onAck = this.onAck;
        if (onAck != null) {
          for (final b in w.pending) {
            if (b.id == id) onAck(Duration(microseconds: _us - b.sent));
          }
        }
        w.pending.removeWhere((b) => b.id == id);
        _checkIdle();
      case 'dropped': // after a caught error, the worker waits for restart
        final f = _failure;
        _failure = null;
        if (f != null && !_ending) _onFailure(f.t, f.cause);
      case 'stopped':
        w.stopped = true;
        w.pending.removeWhere((b) => b.id == -1);
        final stop = _stop;
        if (stop != null && !stop.isCompleted) stop.complete();
      case [Object? error, Object? stack]: // onError
        w.error ??= '$error\n$stack';
    }
  }

  void _exited(_Worker w) {
    _running--;
    w.port.close();
    w.exited.complete();
    if (!w.ready.isCompleted) {
      w.ready.completeError(
        AiWorkerError(w.error ?? 'the AI worker ended before it was ready'),
      );
      return;
    }
    if (w.dead || w != _worker) return; // given up: a restart waits on it
    w.dead = true;
    if (_ending || w.stopped) return _close(); // the end
    final t = w.pending.isEmpty ? (_lastT ?? 0.0) : w.pending.first.lastT;
    _emit(
      AiSessionFailed(
        _session,
        t,
        'worker_ended',
        w.error ?? 'the worker isolate ended',
        '',
        const {},
      ),
    );
    w.pending.clear();
    if (w.stopSent) {
      // a failure inside stop: the end, with no restart
      _stop?.complete();
      return _close();
    }
    _onFailure(t, 'worker_ended');
  }

  /// The watchdog, every second.
  void _watch() {
    final w = _live;
    if (_closed || _ending || w == null || w.pending.isEmpty) return;
    if (_us - w.pending.first.sent <= _watchdog.inMicroseconds) return;
    final t = w.pending.first.lastT;
    _emit(
      AiSessionFailed(
        _session,
        t,
        'no_response',
        'no ack from the worker within ${_watchdog.inMilliseconds} ms',
        '',
        const {},
      ),
    );
    if (w.stopSent) {
      // a failure inside stop: the end, with no restart
      _ending = true;
      w.isolate!.kill(priority: Isolate.immediate);
      _stop?.complete();
      return;
    }
    _onFailure(t, 'no_response');
  }

  /// After the failure's [AiSessionFailed] (and the worker's strips and
  /// report): the loop guard, the notice, then the new session or the end.
  void _onFailure(double t, String cause) {
    _restarting = true;
    final stop = _guard.onFailure(t) == AiRestartDecision.stop;
    _emit(
      AiNoticeOut(
        Alert(
          t,
          stop ? 'monitoring_stopped' : 'monitoring_restart',
          stop ? 'warning' : 'info',
          'device',
          stop ? stoppedDetail : restartDetail,
          {'cause': cause, 'audience': checkPatchAudience},
        ),
        t,
      ),
    );
    final w = _worker!;
    if (stop) {
      _ending = true;
      _checkIdle();
      if (w.exited.isCompleted) return _close();
      if (cause == 'no_response') {
        w.isolate!.kill(priority: Isolate.immediate);
      } else {
        w.commands!.send('stop'); // no session: it ends
      }
      return; // outputs close once it has ended
    }
    if (cause == 'software_error') {
      _newSession(w, t);
    } else {
      _newWorker(t);
    }
  }

  /// A new session in [w], at [t]: 'restart', then the link, status and
  /// lead this client was sent, at t.
  void _newSession(_Worker w, double t) {
    _session++;
    w.commands!.send(('restart', _session, t));
    final link = _link, status = _status, lead = _lead;
    final head = [
      if (link != null)
        link.kind == AiEventKind.connected
            ? AiEvent.connected(t)
            : AiEvent.disconnected(t),
      if (status != null) AiEvent.status(status, t),
      if (lead != null) AiEvent.lead(lead, t),
    ];
    _resent[_session] = head;
    if (head.isNotEmpty) _batch(w, head);
    _restarting = false;
    _checkIdle();
  }

  /// A new worker from the kept bytes, the old one killed first and ended.
  Future<void> _newWorker(double t) async {
    final old = _worker!;
    if (!old.exited.isCompleted) {
      old.dead = true;
      old.isolate!.kill(priority: Isolate.immediate);
    }
    old.dead = true;
    old.pending.clear();
    await old.exited.future;
    if (_closed || _ending) return;
    _Worker w;
    try {
      w = await _spawn();
    } on AiWorkerError catch (e) {
      // the new worker did not build its models: a failure as an end
      _session++;
      _emit(AiSessionFailed(_session, t, 'worker_ended', e.message, '', {}));
      _onFailure(t, 'worker_ended');
      return;
    }
    _worker = w;
    _newSession(w, t);
  }

  void _close() {
    if (_closed) return;
    _closed = true;
    _timer?.cancel();
    _outputs.close();
    final stop = _stop;
    if (stop != null && !stop.isCompleted) stop.complete();
    _checkIdle();
  }
}

/// One worker isolate, as the client sees it.
class _Worker {
  late final RawReceivePort port;
  Isolate? isolate;
  SendPort? commands;
  final Completer<SendPort> ready = Completer();
  final Completer<void> exited = Completer();

  /// Given up (killed, or ended): its messages are ignored.
  bool dead = false;
  bool stopSent = false;
  bool stopped = false;
  String? error;
  int nextBatch = 0;

  /// The batches sent and not acked, oldest first (id -1: the stop); sent:
  /// the client's wall time then, in microseconds.
  final ListQueue<({int id, double lastT, int sent})> pending = ListQueue();
}

/// The worker isolate: builds the models, answers ready, then runs its
/// commands (_WorkerSide).
void _workerMain((SendPort, List<TransferableTypedData>, String) start) {
  final (toMain, models, namer) = start;
  final Uint8List gate, beat, shockable, rhythm, wide, comparator;
  [gate, beat, shockable, rhythm, wide, comparator] = [
    for (final m in models) m.materialize().asUint8List(),
  ];
  final AiBuiltModels built;
  try {
    built = AiModelBytes(
      gate: gate,
      beat: beat,
      shockable: shockable,
      rhythm: rhythm,
      wide: wide,
      comparator: comparator,
      namer: namer,
    ).build();
  } on AiWorkerError catch (e) {
    toMain.send(('failed', e.message));
    return; // no port open: the isolate ends
  }
  _WorkerSide(toMain, built);
}

/// The worker's side (L2b): each command in a try/catch. On a failure: an
/// [AiSessionFailed] 'software_error'; best effort, each in its own try,
/// the session's pending strips (complete false) and its 'error' report;
/// then the session is dropped, and every event after it, the rest of its
/// batch included, until the client sends 'restart' (a new AiSession, then
/// [AiSessionStart]; also session 1's start). An ack for each batch, after
/// its last event. A failure inside stop: [AiSessionFailed], then the end as
/// for a stop.
class _WorkerSide {
  _WorkerSide(this.toMain, this.built) {
    models = _faulty(built.models);
    commands.handler = _command;
    toMain.send(('ready', commands.sendPort));
  }

  final SendPort toMain;
  final AiBuiltModels built;
  late final AiModels models;
  final RawReceivePort commands = RawReceivePort(null, 'AiWorker commands');
  AiSession? session;
  int number = 0;
  double lastT = 0.0;

  // the fault, for the tests (set and read only with asserts on)
  AiFault? fault;
  double faultFrom = 0.0;
  bool faultOnce = true;

  void _command(Object? m) {
    switch (m) {
      case ('batch', int id, List events):
        if (_batch(events)) toMain.send(('ack', id));
      case ('restart', int n, double t):
        number = n;
        lastT = t;
        session = AiSession(models, toMain.send);
        toMain.send(AiSessionStart(n, t));
      case 'snapshot':
        final s = session;
        if (s == null) return;
        try {
          s.snapshot();
        } catch (error, stack) {
          _failed(s, lastT, error, stack);
          toMain.send('dropped');
        }
      case 'stop':
        final s = session;
        session = null;
        if (s != null) {
          try {
            s.stop();
          } catch (error, stack) {
            _failed(s, lastT, error, stack);
          }
        }
        built.close();
        toMain.send('stopped');
        commands.close(); // no port open: the isolate ends
      case ('fault', int kind, double from, bool once):
        assert(() {
          fault = AiFault.values[kind];
          faultFrom = from;
          faultOnce = once;
          return true;
        }());
    }
  }

  /// Each event of a batch to the session; false when the worker has
  /// killed itself (a fault).
  bool _batch(List events) {
    for (final e in events.cast<AiEvent>()) {
      var die = false;
      assert(() {
        final f = fault;
        if (f != null && f != AiFault.exception && e.t >= faultFrom) {
          if (faultOnce) fault = null;
          if (f == AiFault.hang) _spin();
          die = true;
        }
        return true;
      }());
      if (die) {
        Isolate.current.kill(priority: Isolate.immediate);
        return false;
      }
      final s = session;
      if (s == null) continue; // dropped until restart
      lastT = e.t;
      try {
        s.event(e);
      } catch (error, stack) {
        _failed(s, e.t, error, stack);
        toMain.send('dropped');
      }
    }
    return true;
  }

  void _failed(AiSession s, double t, Object error, StackTrace stack) {
    session = null;
    toMain.send(
      AiSessionFailed(
        number,
        t,
        'software_error',
        '$error',
        '$stack',
        _state(s),
      ),
    );
    try {
      s.cutStrips();
    } catch (_) {}
    try {
      s.errorReport();
    } catch (_) {}
  }

  /// The session's state, as far as it can be read.
  static Map<String, Object?> _state(AiSession s) {
    final state = <String, Object?>{};
    void read(String key, Object? Function() value) {
      try {
        state[key] = value();
      } catch (_) {}
    }

    read('samples', () => s.signal.timeline.samples);
    read('now', () => s.signal.timeline.now);
    read('nextTick', () => s.signal.nextTick);
    read('heldSamples', () => s.signal.heldSamples);
    read('gaps', () => s.signal.timeline.gaps.length);
    return state;
  }

  /// The models, with the 'exception' fault before each call (asserts on).
  AiModels _faulty(AiModels m) {
    T call<T>(T Function() run) {
      assert(() {
        if (fault == AiFault.exception && lastT >= faultFrom) {
          if (faultOnce) fault = null;
          throw StateError('injected fault');
        }
        return true;
      }());
      return run();
    }

    return (
      gate: (x) => call(() => m.gate(x)),
      beat: (x) => call(() => m.beat(x)),
      shockable: (x) => call(() => m.shockable(x)),
      rhythm: (x) => call(() => m.rhythm(x)),
      pVt: (x) => call(() => m.pVt(x)),
      wide: (x) => call(() => m.wide(x)),
      comparator: (x) => call(() => m.comparator(x)),
    );
  }

  /// The 'hang' fault: loops for ever.
  static void _spin() {
    while (DateTime.now().microsecondsSinceEpoch > 0) {}
  }
}
