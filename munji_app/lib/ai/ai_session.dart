import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'ai_calls.dart';
import 'ai_signal.dart';
import 'ai_timeline.dart';
import 'decision_layer.dart' show Alert, RecordingRequest;
import 'rate_rules.dart' show pyRound;

/// The version of the AI in this app, sent with every alert as
/// `modelVersion` (the alert contract): the munji_ai commit all the models
/// come from. Change it when a model or the decision layer changes. The
/// server takes only ^[A-Za-z0-9._-]{1,64}$.
const String aiModelVersion = 'munji-ai-4da96f1';

/// What an [AiSession] hands out (L2a), plain data only (alerts, recording
/// requests, numbers, typed lists, strings and maps of them), so that it
/// goes between isolates as it is.
sealed class AiOutput {
  const AiOutput();
}

/// A new alert of the decision layer, with the app's time of the call that
/// sent it (AiCalls' at, the session's seconds).
final class AiAlertOut extends AiOutput {
  const AiAlertOut(this.alert, this.at, {this.serviceT});

  final Alert alert;
  final double at;

  /// The service time (the events' t, L3) when the alert was made:
  /// AiTimeline.tOf of the timeline's now then, so the t of the event that
  /// made it, to one sample (in a packet event, now is the packet's last
  /// sample; in a clock event, now comes from that t). Not of [at]: the
  /// filter's at can be up to a packet before now (the project owner's
  /// decision, L3). null before the first packet.
  final double? serviceT;
}

/// The ECG of one recording request: the patch's own signal, as the
/// timeline keeps it (mV, NaN where missing), and each sample's flag, from
/// [firstSample]. [complete] false: the wear ended before the request's end,
/// and the strip stops there.
final class AiStripOut extends AiOutput {
  const AiStripOut(
    this.request,
    this.mv,
    this.flags, {
    required this.firstSample,
    required this.complete,
    this.serviceT,
  });

  final RecordingRequest request;

  /// The timeline's sample of [mv]'s first value.
  final int firstSample;

  /// The service time (L3) of [firstSample]: AiTimeline.tOf. null before
  /// the first packet.
  final double? serviceT;

  /// A copy: the session's arrays are not shared.
  final Float64List mv;

  /// A copy, as [mv]: AiTimeline.flags.
  final Int8List flags;
  final bool complete;
}

/// The session's state every 10 s of the wear: the timeline's samples and
/// now, AiSignal's next tick, filtered samples held and array length, and
/// the Bluetooth stream's counts.
final class AiHealthOut extends AiOutput {
  const AiHealthOut(
    this.at,
    this.samples,
    this.now,
    this.nextTick,
    this.heldSamples,
    this.capacity,
    this.counts, {
    this.serviceT,
  });

  final double at;

  /// The service time (L3) of the timeline's now: AiTimeline.tOf. null
  /// before the first packet.
  final double? serviceT;
  final int samples;
  final int now;
  final int nextTick;
  final int heldSamples;
  final int capacity;
  final Map<String, int> counts;
}

/// The decision layer's report() as JSON text. [kind]: 'periodic' (every
/// 5 minutes of the wear), 'snapshot' (asked for), 'final' (the wear's end)
/// or 'error' (the report of a session that failed, L2b).
final class AiReportOut extends AiOutput {
  const AiReportOut(this.kind, this.at, this.json, {this.serviceT});

  final String kind;
  final double at;
  final String json;

  /// The service time (L3) of the timeline's now: AiTimeline.tOf. null
  /// before the first packet.
  final double? serviceT;
}

/// The first output of every session of a worker (L2b), numbered from 1:
/// every output after it, up to the next one, is that session's. [t] is the
/// service time (the events' t) of its first event; a session started
/// after a failure starts at the failure's t. ai_worker.dart makes it,
/// never the session.
final class AiSessionStart extends AiOutput {
  const AiSessionStart(this.session, this.t);

  final int session;
  final double t;
}

/// A session failed (L2b): a fault in the app's own software, never a
/// signal problem. [cause]: 'software_error' (caught in the worker),
/// 'no_response' (the watchdog) or 'worker_ended' (the isolate ended
/// without a stop). [t], the failure's service time: the t of the event
/// that failed ('software_error'), or the t of the last event of the oldest
/// batch not acked ('no_response', 'worker_ended'). [state], as far as it
/// can be read: samples, now, nextTick, heldSamples, gaps (the kept gaps'
/// count); empty when the isolate cannot be read.
final class AiSessionFailed extends AiOutput {
  const AiSessionFailed(
    this.session,
    this.t,
    this.cause,
    this.message,
    this.stack,
    this.state,
  );

  final int session;
  final double t;
  final String cause;
  final String message;
  final String stack;
  final Map<String, Object?> state;
}

/// A device notice the worker's client makes (L2b): monitoring_restart or
/// monitoring_stopped, [t] in service time (the alert's t too).
final class AiNoticeOut extends AiOutput {
  const AiNoticeOut(this.alert, this.t);

  final Alert alert;
  final double t;
}

/// What an [AiEvent] is: one of the timeline's events.
enum AiEventKind { packet, status, lead, connected, disconnected, clock }

/// One Bluetooth event or clock tick, with its time t (the session's
/// seconds), as the app's service gives them to the worker.
final class AiEvent {
  /// One notification on the ECG characteristic; the bytes are copied.
  AiEvent.packet(List<int> bytes, this.t)
    : kind = AiEventKind.packet,
      value = Uint8List.fromList(bytes);

  /// The patch's status byte.
  const AiEvent.status(int byte, this.t)
    : kind = AiEventKind.status,
      value = byte;

  /// The LEAD characteristic's byte.
  const AiEvent.lead(int byte, this.t) : kind = AiEventKind.lead, value = byte;

  const AiEvent.connected(this.t) : kind = AiEventKind.connected, value = null;

  const AiEvent.disconnected(this.t)
    : kind = AiEventKind.disconnected,
      value = null;

  /// The app's timer.
  const AiEvent.clock(this.t) : kind = AiEventKind.clock, value = null;

  final AiEventKind kind;
  final double t;

  /// The packet's bytes (a Uint8List), the status or lead byte (an int), or
  /// null.
  final Object? value;
}

/// One wear of the AI (L2a), as the app's service runs it: an [AiSignal]
/// with trimming on (keepSignalSec [AiSignal.liveKeepSec], no rows) and an
/// [AiCalls] that keeps no calls, fed the timeline's events, handing out
/// what the app needs as plain data ([AiOutput]). Pure Dart, no Flutter
/// import, so it runs in the worker's isolate (ai_worker.dart).
///
/// During an event, nothing waits in a list (L2b.1: an event can make an
/// alert, then fail later in the same tick):
///
/// 1. each alert goes out as an [AiAlertOut] the moment the decision layer
///    returns it (AiCalls.onAlert);
/// 2. each recording request is kept as pending the moment it is taken
///    (AiCalls.onRecording); its samples from s0 = max(0, round(start x
///    250)) to s1 = round(end x 250).
///
/// After each event, in this order (so on [AiSession]'s outputs an event's
/// alerts come first, then its strips, health and reports; nothing else is
/// sent during an event):
///
/// 3. each pending strip with s1 at or before the timeline's samples, as an
///    [AiStripOut]: the timeline's raw signal and flags on [s0, s1)
///    (AiTimeline.rawOf and flagsOf: the patch's own mV, NaN where missing;
///    the filter is the models' input, the doctor sees what the patch
///    recorded), complete;
/// 4. while the timeline's samples reach the next health mark (2,500, then
///    every 2,500: 10 s of the wear), an [AiHealthOut];
/// 5. while they reach the next report mark (75,000, then every 75,000: 5
///    minutes), an [AiReportOut] 'periodic' with jsonEncode(report()).
///
/// at is the timeline's now in seconds (the session's own). serviceT (L3)
/// maps an output to the service's clock (the events' t), from the last
/// packet (AiTimeline.tOf). Errors are not caught here (L2b).
class AiSession {
  /// [models]: as [AiSignal] runs them. [out]: each output, in order.
  AiSession(AiModels models, void Function(AiOutput) out) : _out = out {
    calls = AiCalls(
      keepCalls: false,
      onAlert: (a) => _out(AiAlertOut(a.alert, a.at, serviceT: _serviceT)),
      onRecording: _pend,
    );
    signal = AiSignal(
      models,
      calls: calls,
      keepSignalSec: AiSignal.liveKeepSec,
      keepRows: false,
    );
  }

  /// A health mark every 10 s of the wear (in samples).
  static const int healthEvery = 10 * AiSignal.fs;

  /// A periodic report every 5 minutes of the wear (in samples).
  static const int reportEvery = 300 * AiSignal.fs;

  /// The decision layer's calls (no calls kept; for the tests).
  late final AiCalls calls;

  /// The signal side (for the tests).
  late final AiSignal signal;

  final void Function(AiOutput) _out;
  final List<({RecordingRequest request, int s0, int s1})> _pending = [];
  int _nextHealth = healthEvery;
  int _nextReport = reportEvery;
  bool _stopped = false;

  AiTimeline get _tl => signal.timeline;

  /// The session's time in seconds: the timeline's now.
  double get _at => _tl.now / AiSignal.fs;

  /// One event of the wear.
  void event(AiEvent e) {
    switch (e.kind) {
      case AiEventKind.packet:
        packet(e.value as Uint8List, e.t);
      case AiEventKind.status:
        status(e.value as int, e.t);
      case AiEventKind.lead:
        lead(e.value as int, e.t);
      case AiEventKind.connected:
        connected(e.t);
      case AiEventKind.disconnected:
        disconnected(e.t);
      case AiEventKind.clock:
        clock(e.t);
    }
  }

  /// One notification on the ECG characteristic.
  void packet(List<int> bytes, double t) {
    _open();
    _tl.packet(bytes, t);
    _after();
  }

  /// The patch's status byte.
  void status(int byte, double t) {
    _open();
    _tl.status(byte, t);
    _after();
  }

  /// The LEAD characteristic's byte.
  void lead(int byte, double t) {
    _open();
    _tl.lead(byte, t);
    _after();
  }

  void connected(double t) {
    _open();
    _tl.connected(t);
    _after();
  }

  void disconnected(double t) {
    _open();
    _tl.disconnected(t);
    _after();
  }

  /// The app's timer.
  void clock(double t) {
    _open();
    _tl.clock(t);
    _after();
  }

  /// A report now ('snapshot'): L3 asks for one when the app goes to the
  /// background.
  void snapshot() => _out(_report('snapshot'));

  /// The end of the wear: AiSignal.finish() (its alerts and requests as in
  /// 1 and 2 above); [cutStrips]; the health and report marks (4 and 5);
  /// then an [AiReportOut] 'final'. Events after it are a StateError.
  void stop() {
    _open();
    _stopped = true;
    signal.finish();
    cutStrips();
    _marks();
    _out(_report('final'));
  }

  /// The strips still pending. First, best effort, the requests the
  /// decision layer still holds (AiCalls.takeRecordings: a request made in
  /// a tick that failed before its end, L2b.1) become pending; then the
  /// strips whose end has come (complete, 3 above); then every other one
  /// with what there is: cut at the timeline's samples, not complete. At
  /// stop(), and after a failure (L2b, the worker's best effort).
  void cutStrips() {
    try {
      calls.takeRecordings(_at);
    } catch (_) {}
    _readyStrips();
    final n = _tl.samples;
    for (final p in _pending) {
      _out(_strip(p.request, p.s0, math.max(p.s0, math.min(p.s1, n)), false));
    }
    _pending.clear();
  }

  /// The report of a session that failed (L2b): an [AiReportOut] 'error'.
  void errorReport() => _out(_report('error'));

  void _open() {
    if (_stopped) throw StateError('this session has stopped');
  }

  void _after() {
    _readyStrips();
    _marks();
  }

  /// A recording request, pending the moment it is taken (2 above).
  void _pend(AiRecording r) {
    final q = r.request;
    _pending.add((
      request: q,
      s0: math.max(0, pyRound(q.start * AiSignal.fs)),
      s1: pyRound(q.end * AiSignal.fs),
    ));
  }

  void _readyStrips() {
    final n = _tl.samples;
    _pending.removeWhere((p) {
      if (p.s1 > n) return false;
      _out(_strip(p.request, p.s0, p.s1, true));
      return true;
    });
  }

  AiStripOut _strip(RecordingRequest q, int s0, int s1, bool complete) {
    final n = math.max(0, s1 - s0);
    return AiStripOut(
      q,
      n == 0 ? Float64List(0) : Float64List.fromList(_tl.rawOf(s0, s1)),
      n == 0 ? Int8List(0) : Int8List.fromList(_tl.flagsOf(s0, s1)),
      firstSample: s0,
      complete: complete,
      serviceT: _tl.tOf(s0),
    );
  }

  /// The service time (L3) of the timeline's now.
  double? get _serviceT => _tl.tOf(_tl.now);

  AiReportOut _report(String kind) =>
      AiReportOut(kind, _at, jsonEncode(calls.report()), serviceT: _serviceT);

  void _marks() {
    final n = _tl.samples;
    while (n >= _nextHealth) {
      _out(
        AiHealthOut(
          _at,
          n,
          _tl.now,
          signal.nextTick,
          signal.heldSamples,
          signal.capacity,
          Map.of(_tl.stream.counts),
          serviceT: _serviceT,
        ),
      );
      _nextHealth += healthEvery;
    }
    while (n >= _nextReport) {
      _out(_report('periodic'));
      _nextReport += reportEvery;
    }
  }
}
