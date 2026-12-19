import 'dart:async';

import 'package:flutter/widgets.dart';

import '../ai/ai_session.dart';
import '../ai/ai_worker.dart';
import 'real_device_service.dart' show BleEventSink, BleEventSource;

/// A periodic timer, as [Timer.periodic] makes it (a test gives its own).
typedef AiPeriodicTimer = Timer Function(
  Duration period,
  void Function(Timer timer) tick,
);

/// The AI on the patch's Bluetooth (L3; the design's decisions 3 and 4 and
/// its section 6): a [BleEventSink] of the device service, its events in
/// batches to the AI worker ([AiWorkerClient], with its restarts), and one
/// stream of what the AI hands out ([outputs]) for the screens.
///
/// The clock: one Stopwatch, started with the service; an event's t is its
/// seconds, taken in the sink's call. Never DateTime.now() for t: it jumps
/// when the phone's time or zone changes. [wallOf] gives the wall time of a
/// service time, for display and reports only.
///
/// The batches: a packet goes into the buffer; a status, lead, connected
/// or disconnected event goes in too, and the buffer is sent at once; every
/// [flushEvery] the buffer is sent, if it has anything; every [clockEvery]
/// a clock event goes in. Order is kept.
///
/// The app's lifecycle: one report ([AiWorkerClient.snapshot]) each time
/// the app leaves the foreground: at hidden, or at paused when hidden was
/// not seen since the last resumed (and not again on the way back, through
/// hidden, until resumed).
class AiService with WidgetsBindingObserver implements BleEventSink {
  AiService._(this._device, this._client, this._clock, this._wallAtStart);

  /// How often the buffer is sent, if it has anything.
  static const Duration flushEvery = Duration(milliseconds: 250);

  /// How often a clock event goes in.
  static const Duration clockEvery = Duration(milliseconds: 500);

  /// Starts the AI for [device]: the models' [bytes]
  /// ([AiModelBytes.fromAssets] by default) to a new worker
  /// ([AiWorkerClient.start]); then the clock, the sink added to [device],
  /// the lifecycle observer added and the two timers started. A model that
  /// does not build: the worker's [AiWorkerError].
  ///
  /// For the tests: [clock] (seconds, monotonic; by default the service's
  /// Stopwatch), [wall] (the wall time at start; by default DateTime.now)
  /// and [periodic] (the two timers; by default Timer.periodic), so a test
  /// drives them and gives each event the t it wants.
  static Future<AiService> start(
    BleEventSource device, {
    AiModelBytes? bytes,
    double Function()? clock,
    DateTime Function()? wall,
    AiPeriodicTimer? periodic,
  }) async {
    final client = await AiWorkerClient.start(
      bytes ?? await AiModelBytes.fromAssets(),
    );
    final double Function() t;
    if (clock != null) {
      t = clock;
    } else {
      final watch = Stopwatch()..start();
      t = () => watch.elapsedMicroseconds / 1e6;
    }
    final service = AiService._(device, client, t, (wall ?? DateTime.now)());
    final timer = periodic ?? Timer.periodic;
    service._flushTimer = timer(flushEvery, (_) => service._send());
    service._clockTimer = timer(clockEvery, (_) => service._tick());
    WidgetsBinding.instance.addObserver(service);
    device.addSink(service);
    return service;
  }

  final BleEventSource _device;
  final AiWorkerClient _client;
  final double Function() _clock;
  final DateTime _wallAtStart;
  late final Timer _flushTimer;
  late final Timer _clockTimer;
  List<AiEvent> _buffer = [];
  bool _left = false; // left the foreground since the last resumed
  bool _stopped = false;
  Future<void>? _stopping;

  /// What the AI hands out, in order, as the worker client gives it
  /// ([AiWorkerClient.outputs]); broadcast. It closes when monitoring ends.
  /// In the app, use `MunjiDevice.aiOutputs`.
  late final Stream<AiOutput> outputs = _client.outputs.asBroadcastStream();

  /// The wall time of [serviceT]: the wall time at start plus it. For
  /// display and reports only.
  DateTime wallOf(double serviceT) =>
      _wallAtStart.add(Duration(microseconds: (serviceT * 1e6).round()));

  /// The worker client (for the tests).
  @visibleForTesting
  AiWorkerClient get client => _client;

  /// Told of each batch as it is sent (for the tests).
  @visibleForTesting
  void Function(List<AiEvent> batch)? onBatch;

  /// Completes when every batch sent so far has been acked
  /// ([AiWorkerClient.idle]; for the tests).
  @visibleForTesting
  Future<void> idle() => _client.idle();

  // ------------------------------------------------------------ the sink
  @override
  void packet(List<int> bytes) {
    if (!_stopped) _buffer.add(AiEvent.packet(bytes, _clock()));
  }

  @override
  void status(int byte) => _now(AiEvent.status(byte, _clock()));

  @override
  void lead(int byte) => _now(AiEvent.lead(byte, _clock()));

  @override
  void connected() => _now(AiEvent.connected(_clock()));

  @override
  void disconnected() => _now(AiEvent.disconnected(_clock()));

  // ------------------------------------------------------------ the app
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.resumed:
        _left = false;
      case AppLifecycleState.hidden || AppLifecycleState.paused:
        if (_left) return;
        _left = true;
        _snapshot();
      case AppLifecycleState.inactive || AppLifecycleState.detached:
    }
  }

  /// The end of monitoring: the sink and the observer removed and the
  /// timers cancelled, so nothing more comes in; the buffer sent; then
  /// [AiWorkerClient.stop] (the final report). Safe to call twice.
  Future<void> stop() => _stopping ??= _stop();

  Future<void> _stop() async {
    _stopped = true;
    _device.removeSink(this);
    WidgetsBinding.instance.removeObserver(this);
    _flushTimer.cancel();
    _clockTimer.cancel();
    _send();
    await _client.stop();
  }

  void _now(AiEvent e) {
    if (_stopped) return;
    _buffer.add(e);
    _send();
  }

  void _tick() {
    if (!_stopped) _buffer.add(AiEvent.clock(_clock()));
  }

  /// The buffer to the worker, if it has anything.
  void _send() {
    if (_buffer.isEmpty) return;
    final batch = _buffer;
    _buffer = [];
    onBatch?.call(List.unmodifiable(batch));
    _client.send(batch);
  }

  /// A report now, after the events so far.
  void _snapshot() {
    if (_stopped) return;
    _send();
    _client.snapshot();
  }
}

/// One output of the AI and the wall time it stands for.
final class AiReceived {
  const AiReceived(this.output, this.wall);
  final AiOutput output;
  final DateTime wall;
}

/// The AI's outputs for the app's whole life (L3.1): one stream that never
/// changes and never closes, fed by each [AiService] in turn ([attach]),
/// each output with its wall time ([AiReceived]).
///
/// The wall time: AiService.wallOf of the output's serviceT (an alert, a
/// strip, a report, a health), or of its t (a session's start or failure,
/// a notice). A report made before its session's first packet has no
/// serviceT (the project owner's decision, L3.1: not a bug): it gets the
/// wall of the last time this attach saw (at least its session's start),
/// or wallOf(0) if none. An alert, a strip or a health with none is a bug:
/// an assert, and in release the same wall, logged.
///
/// While nobody listens, an [AiHealthOut] is dropped (a status snapshot:
/// the next one replaces it); every other output waits in memory until the
/// listener comes. After that, health goes through like the rest.
class AiHub {
  final StreamController<AiReceived> _controller = StreamController();

  /// The [AiHealthOut]s dropped while nobody listened (for the tests).
  @visibleForTesting
  int droppedHealth = 0;

  /// One listener for the life of the hub: a second listen throws
  /// StateError (a single-subscription stream's own rule). It never closes.
  Stream<AiReceived> get stream => _controller.stream;

  /// Listens to [outputs] at once and forwards each output, in order, with
  /// its wall time from [wallOf]. Completes when [outputs] is done; the hub
  /// stays open. An error on [outputs] is logged, not forwarded (the worker
  /// client sends none; a guard). Two attaches may overlap: each forwards
  /// its own outputs as they come, with no order between them.
  Future<void> attach(
    Stream<AiOutput> outputs,
    DateTime Function(double serviceT) wallOf,
  ) {
    final done = Completer<void>();
    double? last; // the last output's own time
    outputs.listen(
      (o) {
        final own = _timeOf(o);
        final double t;
        if (own != null) {
          t = last = own;
        } else {
          assert(o is AiReportOut, 'an AI output with no serviceT: $o');
          if (o is! AiReportOut) {
            debugPrint('[ai] ${o.runtimeType} with no serviceT: the last wall');
          }
          t = last ?? 0;
        }
        if (o is AiHealthOut && !_controller.hasListener) {
          droppedHealth++;
          return;
        }
        _controller.add(AiReceived(o, wallOf(t)));
      },
      onError: (Object e, StackTrace s) =>
          debugPrint('[ai] an error on the AI outputs, not forwarded: $e'),
      onDone: done.complete,
    );
    return done.future;
  }

  /// The output's own time: its serviceT, or its t.
  static double? _timeOf(AiOutput o) => switch (o) {
    AiAlertOut(:final serviceT) => serviceT,
    AiStripOut(:final serviceT) => serviceT,
    AiReportOut(:final serviceT) => serviceT,
    AiHealthOut(:final serviceT) => serviceT,
    AiSessionStart(:final t) => t,
    AiSessionFailed(:final t) => t,
    AiNoticeOut(:final t) => t,
  };
}
