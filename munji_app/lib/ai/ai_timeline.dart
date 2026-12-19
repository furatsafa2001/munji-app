import 'dart:math' as math;
import 'dart:typed_data';

import '../services/device_config.dart';
import 'packet_stream.dart';

/// One run of missing samples on the timeline: [first, end) and why.
typedef TimelineGap = ({int first, int end, GapCause cause});

/// The AI path's timeline from the patch's Bluetooth, as munji-ai's
/// reference keeps it: munji_ai/inference/app_reference.py, PhoneRun, and
/// the timeline of AppReference (push, stop, missing, new_measurement,
/// mark_lead_off, _resume), section "Gaps and new measurements".
///
/// - Every event goes through [PacketStream], then its items in order, then
///   the clock.
/// - Missing samples keep their place on the timeline and are never filled:
///   NaN in [raw], their cause's code in [flags]. A sample's number is its
///   time (sample / 250 s from the first).
/// - While no packet comes, the clock adds the missing samples, whole
///   packets, [PacketStream.clockMarginS] + one packet behind it, so it
///   never counts more than the sequence will say; the first packet back
///   adds the rest.
/// - [gaps] are [first, end, cause]; a run that touches the last one with
///   the same cause joins it.
/// - [measurements] holds each measurement's first sample.
/// - A lead off marks the samples of the second before it off.
/// - Trimming (L1, the app's own: munji-ai keeps the whole wear):
///   [trimBefore] forgets the samples before a sample, never backwards, and
///   the gaps that end by then. Sample numbers stay the wear's own: [raw]
///   and [flags] are the kept part, from [first]; [flagAt], [flagsOf] and
///   [anyGap] take sample numbers, and a read before [first] is a
///   StateError, never a wrong value. The kept part stays where it is in
///   the arrays; before they grow it moves to their start, and they grow
///   only if it still does not fit ([capacity]). Never trimmed, the
///   timeline is the whole wear, as the reference's.
///
/// The signal side (the filter, the gate, the beat model, ShockableNet and
/// RhythmNet, mark_lead_off's check that no tick read the samples yet, and
/// what to keep) is lib/ai/ai_signal.dart, a [TimelineListener]. Not here:
/// the app's clock (it waits for the engineer's test, stage 2b).
class AiTimeline {
  /// [listener]: told of the timeline's changes as they happen (the
  /// signal side); none, and the timeline runs on its own.
  AiTimeline({this.listener});

  final TimelineListener? listener;

  /// The patch's Bluetooth as this timeline reads it.
  final PacketStream stream = PacketStream();

  Float64List _raw = Float64List(1 << 16);
  Int8List _flags = Int8List(1 << 16);
  int _base = 0; // the sample in _raw[0] and _flags[0]
  int _first = 0; // the oldest sample kept
  int _n = 0;
  int _now = 0;
  bool _stopped = false;
  bool _pendingNew = false;
  final List<int> _measurements = [0];
  final List<TimelineGap> _gaps = [];

  // PhoneRun's: the timeline's length and the phone's time when the last
  // packet came, and the missing samples the clock has added since.
  int _nLast = 0;
  double? _tLast;
  int _counted = 0;

  /// The timeline's length in samples, missing ones included (n_raw).
  int get samples => _n;

  /// The app's time in samples: what it knows reaches here (_now).
  int get now => _now;

  /// The service time (the events' t) of [sample] (L3), read from the last
  /// packet: its t plus the samples since its last one at 250 Hz. null
  /// before the first packet.
  double? tOf(int sample) {
    final tLast = _tLast;
    return tLast == null
        ? null
        : tLast + (sample - _nLast) / DeviceConfig.sampleRateHz;
  }

  /// The oldest sample kept: 0 until [trimBefore] forgets the start of the
  /// wear.
  int get first => _first;

  /// The arrays' length in samples (for the tests and the service's health
  /// report).
  int get capacity => _raw.length;

  /// Each sample kept in mV, [first, samples): index i is sample first + i
  /// (with nothing trimmed, the whole wear); NaN where missing. A view: read
  /// only.
  Float64List get raw =>
      Float64List.sublistView(_raw, _first - _base, _n - _base);

  /// Each kept sample's flag (NO_DATA), as [raw]: -1 lead not reported, 0
  /// leads on, 1 a lead off; missing: [GapCause.code]. A view: read only.
  Int8List get flags =>
      Int8List.sublistView(_flags, _first - _base, _n - _base);

  /// The flag of sample [i]; a StateError before [first].
  int flagAt(int i) {
    _kept(i);
    RangeError.checkValueInInterval(i, _first, _n - 1, 'i');
    return _flags[i - _base];
  }

  /// The flags of samples [start, end), as a view (read only): index i is
  /// sample start + i; a StateError when start is before [first].
  Int8List flagsOf(int start, int end) {
    _kept(start);
    RangeError.checkValidRange(start, end, _n);
    return Int8List.sublistView(_flags, start - _base, end - _base);
  }

  /// Samples [start, end) in mV, as [flagsOf] (L2a): a view (read only),
  /// index i is sample start + i, NaN where missing; a StateError when start
  /// is before [first].
  Float64List rawOf(int start, int end) {
    _kept(start);
    RangeError.checkValidRange(start, end, _n);
    return Float64List.sublistView(_raw, start - _base, end - _base);
  }

  /// Whether a gap (a run of missing samples) overlaps [start, end). With
  /// [start] before [first]: true when a kept gap overlaps it, else a
  /// StateError (a gap forgotten could have).
  bool anyGap(int start, int end) {
    if (end <= start) return false;
    for (var k = _gaps.length - 1; k >= 0; k--) {
      final g = _gaps[k];
      if (g.end <= start) break; // the gaps before end earlier still
      if (g.first < end) return true;
    }
    _kept(start);
    return false;
  }

  /// Forget the samples before [sample] and the gaps that end at or before
  /// it. A sample before [first] does nothing (never backwards); one past
  /// [samples] is an ArgumentError.
  void trimBefore(int sample) {
    if (sample > _n) {
      throw ArgumentError.value(
        sample,
        'sample',
        'past the timeline\'s end ($_n)',
      );
    }
    if (sample <= _first) return;
    _first = sample;
    var drop = 0;
    while (drop < _gaps.length && _gaps[drop].end <= sample) {
      drop++;
    }
    if (drop > 0) _gaps.removeRange(0, drop);
  }

  void _kept(int sample) {
    if (sample < _first) {
      throw StateError(
        'sample $sample is trimmed: the timeline keeps from sample $_first',
      );
    }
  }

  /// Each measurement's first sample.
  List<int> get measurements => List.unmodifiable(_measurements);

  /// Each run of missing samples, in order.
  List<TimelineGap> get gaps => List.unmodifiable(_gaps);

  /// The samples stopped (a gap) and have not come back.
  bool get stopped => _stopped;

  /// One Bluetooth notification on the ECG characteristic.
  void packet(List<int> data, double t) => _feed(stream.packet(data, t), t);

  /// The patch's status byte.
  void status(int byte, double t) => _feed(stream.status(byte, t), t);

  /// The LEAD characteristic's byte.
  void lead(int byte, double t) => _feed(stream.lead(byte, t), t);

  void connected(double t) => _feed(stream.connected(t), t);

  void disconnected(double t) => _feed(stream.disconnected(t), t);

  /// The app's own timer: while no packet comes, it counts the missing
  /// samples.
  void clock(double t) => _feed(const [], t);

  /// Samples given as samples, all with the lead status [leadOff] (null:
  /// not reported), as app_reference.py push(raw, lead_off): onto the
  /// timeline as they are, not through [stream] (8-5: a recording run as
  /// export/app_golden.py's version 1 runs it, with no gap). A timeline is
  /// fed this way or through the Bluetooth events above, not both.
  void push(Float64List mv, {bool? leadOff}) => _push(mv, leadOff);

  // ------------------------------------------------------------ PhoneRun
  void _feed(List<StreamItem> items, double t) {
    for (final it in items) {
      switch (it) {
        case StreamSamples(:final mv, :final leadOff):
          _push(mv, leadOff);
          _nLast = _n;
          _tLast = t;
          _counted = 0;
        case StreamMissing(:final n, :final cause):
          _missing(n - _counted, cause, _nowAt(t));
          _counted = 0;
        case StreamNewMeasurement():
          _pendingNew = true;
        case StreamLeadOffBack(:final n):
          _markLeadOff(n);
        case StreamStopped():
          _stop(_nowAt(t));
      }
    }
    _clock(t);
  }

  int _nowAt(double t) {
    final tLast = _tLast;
    return tLast == null
        ? _nLast
        : _nLast + pyRound((t - tLast) * DeviceConfig.sampleRateHz);
  }

  /// Missing samples, whole packets, up to [PacketStream.clockMarginS] + one
  /// packet behind the clock.
  void _clock(double t) {
    final tLast = _tLast;
    if (tLast == null) return;
    final due =
        ((t - tLast - PacketStream.clockMarginS - PacketStream.periodS) /
                PacketStream.periodS)
            .toInt() *
        DeviceConfig.samplesPerPacket;
    final n = due - _counted;
    if (n <= 0) return;
    _counted += n;
    _missing(n, stream.stoppedCause ?? GapCause.bluetooth, _nowAt(t));
  }

  // ------------------------------------------------------------ the timeline
  void _push(Float64List mv, bool? leadOff) {
    if (mv.isEmpty) return;
    for (final v in mv) {
      if (!v.isFinite) {
        throw ArgumentError(
          'a sample that is not a number: give missing '
          'samples as missing, never as NaN',
        );
      }
    }
    if (_stopped) _resume();
    _grow(_n + mv.length);
    final at = _n - _base;
    _flags.fillRange(
      at,
      at + mv.length,
      leadOff == null ? -1 : (leadOff ? 1 : 0),
    );
    _raw.setRange(at, at + mv.length, mv);
    _n += mv.length;
    _now = _n;
    listener?.samplesCame(mv);
  }

  void _stop(int now) {
    _now = math.max(_now, now);
    if (_stopped) return;
    _stopped = true;
    listener?.samplesStopped();
  }

  void _missing(int n, GapCause cause, int now) {
    _stop(now);
    if (n <= 0) return;
    final first = _n;
    _grow(_n + n);
    final at = _n - _base;
    _flags.fillRange(at, at + n, cause.code);
    _raw.fillRange(at, at + n, double.nan);
    _n += n;
    _now = math.max(_now, _n);
    final last = _gaps.isEmpty ? null : _gaps.last;
    if (last != null && last.end == first && last.cause == cause) {
      _gaps[_gaps.length - 1] = (first: last.first, end: _n, cause: cause);
    } else {
      _gaps.add((first: first, end: _n, cause: cause));
    }
    listener?.samplesMissing(n);
  }

  void _markLeadOff(int n) {
    final hi = _n;
    final lo = math.max(0, hi - n);
    listener?.checkLeadOff(lo);
    // AiSignal's check throws first; this guards a timeline used alone
    _kept(lo);
    for (var i = lo - _base; i < hi - _base; i++) {
      if (_flags[i] < 2) _flags[i] = 1;
    }
  }

  void _resume() {
    listener?.samplesResumed(_pendingNew);
    if (_pendingNew) _measurements.add(_n);
    _stopped = _pendingNew = false;
  }

  /// Room up to sample [need]: the kept part moves to the arrays' start
  /// first, and they grow only if it still does not fit.
  void _grow(int need) {
    if (need - _base <= _raw.length) return;
    final kept = _n - _first;
    if (_first > _base) {
      _raw.setRange(0, kept, _raw, _first - _base);
      _flags.setRange(0, kept, _flags, _first - _base);
      _base = _first;
      if (need - _base <= _raw.length) return;
    }
    final size = math.max(need - _base, 2 * _raw.length);
    _raw = Float64List(size)..setRange(0, kept, _raw);
    _flags = Int8List(size)..setRange(0, kept, _flags);
  }
}

/// What the signal side hears from an [AiTimeline], in the order and at
/// the places app_reference.py does it (push, stop, missing, _resume,
/// mark_lead_off). The timeline has changed already when it is told,
/// except for [checkLeadOff], which comes before the samples are marked.
abstract interface class TimelineListener {
  /// Samples came, [mv] (their flags and the timeline's length set).
  void samplesCame(Float64List mv);

  /// The samples stopped (a gap starts): once per gap.
  void samplesStopped();

  /// [n] missing samples took their place on the timeline (after
  /// [samplesStopped]).
  void samplesMissing(int n);

  /// The samples come back after a gap, before they are added; in a new
  /// measurement when [newMeasurement].
  void samplesResumed(bool newMeasurement);

  /// The samples from [first] to the timeline's end are about to be marked
  /// lead off: throw if that is too late.
  void checkLeadOff(int first);
}
