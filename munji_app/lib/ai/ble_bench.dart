import 'dart:collection';

import '../services/device_config.dart';
import 'packet_stream.dart';

/// One run of lost packets, as the bench shows it.
class BenchGap {
  const BenchGap({
    required this.at,
    required this.t,
    required this.packets,
    required this.cause,
  });

  /// The phone's clock when the packet that told of it came.
  final DateTime at;

  /// The Stopwatch then, in seconds.
  final double t;

  /// Packets lost.
  final int packets;
  final GapCause cause;
}

/// The engineer's numbers for the Bluetooth link, for the live readings
/// screen: the patch's Bluetooth through the AI path's [PacketStream]
/// (munji_ai/inference/ble_packets.py), beside the app's own counter.
///
/// Every event reads two clocks: a Stopwatch (monotonic; on an iPhone it may
/// stop while the phone sleeps), which is the time [PacketStream] gets, and
/// the phone's clock ([DateTime.now]; it may jump). Both are shown, so a
/// bench test can tell which one to trust.
///
/// Only counts are kept, never the samples: its memory does not grow over a
/// long test.
class BleBench {
  BleBench({double Function()? monotonic, DateTime Function()? wall})
    : _monotonic = monotonic ?? _stopwatch(),
      _wall = wall ?? DateTime.now {
    _resetT = _monotonic();
    _resetWall = _wall();
  }

  /// How many gaps the screen lists.
  static const int lastGapsKept = 5;

  static double Function() _stopwatch() {
    final s = Stopwatch()..start();
    return () => s.elapsedMicroseconds / 1e6;
  }

  final double Function() _monotonic;
  final DateTime Function() _wall;

  /// The AI path's reading of the link. Never replaced, also not by
  /// [reset], so the sequence goes on and a gap across a reset is counted.
  final PacketStream stream = PacketStream();

  Map<String, int> _base = const {};
  int _refused = 0;
  late double _resetT;
  late DateTime _resetWall;
  final _gaps = ListQueue<BenchGap>();

  // The current measurement: its first packet on both clocks, its last
  // packet, and the packets that came and were lost after the first.
  double? _startT;
  DateTime? _startWall;
  double _lastT = 0;
  DateTime _lastWall = DateTime.fromMicrosecondsSinceEpoch(0);
  int _arrivedSinceStart = 0;
  int _lostSinceStart = 0;

  // ------------------------------------------------------------ the events
  void packet(List<int> bytes) {
    final t = _monotonic();
    final w = _wall();
    final List<StreamItem> items;
    try {
      items = stream.packet(bytes, t);
    } on ArgumentError {
      _refused++;
      return;
    }
    for (final it in items) {
      switch (it) {
        case StreamMissing(:final n, :final cause):
          final packets = n ~/ DeviceConfig.samplesPerPacket;
          _gaps.addFirst(BenchGap(at: w, t: t, packets: packets, cause: cause));
          if (_gaps.length > lastGapsKept) _gaps.removeLast();
          _lostSinceStart += packets;
        case StreamNewMeasurement():
          _startT = null;
        case StreamSamples():
          if (_startT == null) {
            _startT = t;
            _startWall = w;
            _arrivedSinceStart = 0;
            _lostSinceStart = 0;
          } else {
            _arrivedSinceStart++;
          }
          _lastT = t;
          _lastWall = w;
        case StreamLeadOffBack() || StreamStopped():
          break;
      }
    }
  }

  void lead(int byte) => stream.lead(byte, _monotonic());

  void status(int byte) => stream.status(byte, _monotonic());

  void connected() => stream.connected(_monotonic());

  void disconnected() => stream.disconnected(_monotonic());

  /// Zero every count and both clocks; the rate starts again from the next
  /// packet.
  void reset() {
    _base = Map.of(stream.counts);
    _refused = 0;
    _resetT = _monotonic();
    _resetWall = _wall();
    _gaps.clear();
    _startT = null;
  }

  // ------------------------------------------------------------ the numbers
  int _since(String key) => stream.counts[key]! - (_base[key] ?? 0);

  /// Packets that came, duplicates not counted.
  int get packets => _since('packets');

  /// Packets lost, by the rule (lost_packets).
  int get lostPackets => _since('lost_packets');
  int get gaps => _since('gaps');
  int get duplicates => _since('duplicates');
  int get newMeasurements => _since('new_measurements');

  /// Notifications that are not one packet (not 18 bytes): not read.
  int get refused => _refused;

  /// Seconds since the last reset, on the Stopwatch.
  double get sinceResetSeconds => _monotonic() - _resetT;

  /// Seconds since the last reset, on the phone's clock.
  double get sinceResetWallSeconds =>
      _wall().difference(_resetWall).inMicroseconds / 1e6;

  /// The patch's packets per second in the current measurement, on the
  /// Stopwatch: (packets that came after its first + packets lost after it)
  /// / (the last packet's time - the first's). The first packet is time
  /// zero, so it is not counted. Null before a second packet.
  double? get deviceRate {
    final s = _startT;
    if (s == null) return null;
    return _rate(_lastT - s);
  }

  /// [deviceRate] on the phone's clock.
  double? get deviceRateWall {
    final s = _startWall;
    if (_startT == null || s == null) return null;
    return _rate(_lastWall.difference(s).inMicroseconds / 1e6);
  }

  double? _rate(double seconds) {
    final n = _arrivedSinceStart + _lostSinceStart;
    return n == 0 || seconds <= 0 ? null : n / seconds;
  }

  /// The last gaps, newest first.
  List<BenchGap> get lastGaps => List.unmodifiable(_gaps);
}
