import '../ai/packet_stream.dart';
import 'device_config.dart';

/// The app's packet-loss counter: what the home screen and the live readings
/// screen show as dropped packets (RealMunjiDeviceService.droppedPackets and
/// packetsReceived).
///
/// The loss is counted by the team's rule, [PacketStream] (agreed 16 December
/// 2026, munji_ai/inference/ble_packets.py), so the AI path, the bench and
/// this counter read the link alike. It is the packets the sequence proves
/// were sent and not received, within one connection:
/// - a duplicate (the same sequence again) is not a loss;
/// - a new measurement (a lead off, the charger, switched off, a restart) is
///   not a loss: the screen already says what it is;
/// - the gap before a connection's first packet is not counted: the link was
///   down, and the screen already said so.
///
/// It is fed what BleBench is fed. Only counts are kept, never the samples.
class LinkCounter {
  /// [monotonic]: a monotonic clock in seconds, the time [PacketStream] gets.
  /// The default is a Stopwatch, as BleBench's. Which clock the app trusts
  /// (a Stopwatch may stop while an iPhone sleeps) waits for the engineer's
  /// Bluetooth test (task 2b).
  LinkCounter({double Function()? monotonic})
    : _monotonic = monotonic ?? _stopwatch();

  static double Function() _stopwatch() {
    final s = Stopwatch()..start();
    return () => s.elapsedMicroseconds / 1e6;
  }

  final double Function() _monotonic;

  /// The rule. Never replaced, also not by [reset], so the sequence goes on
  /// and a gap across a reset is counted.
  final PacketStream _stream = PacketStream();

  /// The stream's counts at the last [reset].
  Map<String, int> _base = const {};
  int _lost = 0;
  int _refused = 0;

  /// A packet was taken since the last [connected].
  bool _firstTaken = false;

  // ------------------------------------------------------------ the events

  /// One ECG notification.
  void packet(List<int> bytes) {
    final List<StreamItem> items;
    try {
      items = _stream.packet(bytes, _monotonic());
    } on ArgumentError {
      _refused++; // not one packet: nothing else changes
      return;
    }
    if (items.isEmpty) return; // a duplicate: nothing changes
    if (_firstTaken && !items.any((it) => it is StreamNewMeasurement)) {
      for (final it in items) {
        if (it is StreamMissing) {
          _lost += it.n ~/ DeviceConfig.samplesPerPacket;
        }
      }
    }
    _firstTaken = true;
  }

  /// The LEAD characteristic's byte.
  void lead(int byte) => _stream.lead(byte, _monotonic());

  /// The patch's status byte.
  void status(int byte) => _stream.status(byte, _monotonic());

  /// The link came up.
  void connected() {
    _stream.connected(_monotonic());
    _firstTaken = false;
  }

  /// The link went down.
  void disconnected() => _stream.disconnected(_monotonic());

  /// Zero the counts. The sequence is not forgotten, so a gap across a reset
  /// is still counted (as BleBench.reset).
  void reset() {
    _base = Map.of(_stream.counts);
    _lost = 0;
    _refused = 0;
  }

  // ------------------------------------------------------------ the numbers

  int _since(String key) => _stream.counts[key]! - (_base[key] ?? 0);

  /// Packets taken since the last [reset]; a duplicate is not one.
  int get received => _since('packets');

  /// Packets lost since the last [reset], by the rule above.
  int get lost => _lost;

  /// Packets that came twice since the last [reset].
  int get duplicates => _since('duplicates');

  /// Notifications that are not one packet (not 18 bytes) since the last
  /// [reset]: not read.
  int get refused => _refused;
}
