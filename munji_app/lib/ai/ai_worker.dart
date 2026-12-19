import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter/services.dart' show rootBundle;

import 'ai_session.dart';
import 'ai_signal.dart' show AiModels;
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

/// The AI in its own isolate (L2a), on the main isolate's side: one
/// [AiSession] in a worker isolate, fed batches of events; its outputs come
/// back on [outputs], in the order the session sent them.
///
/// Every message of the worker comes on one port (its outputs, its errors
/// and its exit), so their order holds. The worker catches nothing while it
/// runs (L2b): if the isolate dies, one [AiWorkerFailed] on [outputs], and
/// the stream closes.
class AiWorkerClient {
  AiWorkerClient._();

  static int _running = 0;

  /// Worker isolates started and not ended yet (for the tests).
  static int get running => _running;

  /// Spawns the worker and sends it the models' bytes
  /// (TransferableTypedData); the worker builds them and a session, then
  /// answers ready. A model that does not build: an [AiWorkerError] with the
  /// worker's message, once its isolate has ended.
  static Future<AiWorkerClient> start(AiModelBytes bytes) async {
    final client = AiWorkerClient._();
    final port = client._port = RawReceivePort(client._handle, 'AiWorker');
    try {
      await Isolate.spawn(
        _workerMain,
        (
          port.sendPort,
          [
            for (final b in [
              bytes.gate,
              bytes.beat,
              bytes.shockable,
              bytes.rhythm,
              bytes.wide,
              bytes.comparator,
            ])
              TransferableTypedData.fromList([b]),
          ],
          bytes.namer,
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
    client._commands = await client._ready.future;
    return client;
  }

  late final RawReceivePort _port;
  final Completer<SendPort> _ready = Completer();
  SendPort? _commands;
  final StreamController<AiOutput> _outputs = StreamController();
  Completer<void>? _stop;
  bool _final = false;
  String? _failure;

  /// The session's outputs, in order; it closes when the isolate ends.
  Stream<AiOutput> get outputs => _outputs.stream;

  /// A batch of events, in order.
  void send(List<AiEvent> events) => _send(events);

  /// Asks for a report now ([AiSession.snapshot]).
  void snapshot() => _send('snapshot');

  /// The end of the wear ([AiSession.stop]): completes once the final report
  /// has come; then the worker closes its models and its isolate ends.
  Future<void> stop() {
    final stop = _stop;
    if (stop != null) return stop.future;
    _send('stop');
    return (_stop = Completer()).future;
  }

  void _send(Object message) {
    final commands = _commands;
    if (commands == null || _stop != null) {
      throw StateError('the AI worker is not running');
    }
    commands.send(message);
  }

  void _handle(Object? m) {
    switch (m) {
      case AiOutput():
        _outputs.add(m);
        if (m is AiReportOut && m.kind == 'final') {
          _final = true;
          _stop?.complete();
        }
      case ('ready', SendPort commands):
        _ready.complete(commands);
      case ('failed', String message):
        _failure = message;
      case [Object? error, Object? stack]: // onError
        _failure ??= '$error\n$stack';
      case null: // onExit
        _exited();
    }
  }

  void _exited() {
    _running--;
    _port.close();
    if (!_ready.isCompleted) {
      _ready.completeError(
        AiWorkerError(_failure ?? 'the AI worker ended before it was ready'),
      );
    } else if (_failure != null || !_final) {
      final message = _failure ?? 'the AI worker ended';
      _outputs.add(AiWorkerFailed(message));
      final stop = _stop;
      if (stop != null && !stop.isCompleted) {
        stop.completeError(AiWorkerError(message));
      }
    }
    _outputs.close();
  }
}

/// The worker isolate: builds the models and a session, answers ready,
/// then gives each batch to the session event by event; 'snapshot' and
/// 'stop' as [AiSession]'s. After stop, it closes its models and its port,
/// and the isolate ends. Nothing is caught while it runs (L2b).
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
  final session = AiSession(built.models, toMain.send);
  final commands = RawReceivePort(null, 'AiWorker commands');
  commands.handler = (Object? m) {
    switch (m) {
      case List events:
        for (final e in events) {
          session.event(e as AiEvent);
        }
      case 'snapshot':
        session.snapshot();
      case 'stop':
        session.stop();
        built.close();
        commands.close();
    }
  };
  toMain.send(('ready', commands.sendPort));
}
