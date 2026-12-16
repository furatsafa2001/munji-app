import 'dart:math' as math;
import 'dart:typed_data';

import '../services/device_config.dart';
import '../services/ecg_packet.dart';
import 'ai_input.dart';

/// Why the ECG stopped, and the flag its missing samples get on the
/// timeline: NO_DATA in munji_ai/inference/app_reference.py. [name] is the
/// cause as the golden files write it.
enum GapCause {
  bluetooth(2),
  patch(3),
  intended(4);

  const GapCause(this.code);

  final int code;
}

/// One thing the app makes of the patch's Bluetooth, in order
/// (munji_ai/inference/ble_packets.py, PacketStream).
sealed class StreamItem {
  const StreamItem();
}

/// A packet's 8 samples (mV) and the lead status then: true, false, or null
/// before the LEAD characteristic was read.
final class StreamSamples extends StreamItem {
  const StreamSamples(this.mv, this.leadOff);

  final Float64List mv;
  final bool? leadOff;
}

/// [n] samples missing before the next samples: all of the gap (a reader
/// that has counted some of it by its clock counts only the rest).
final class StreamMissing extends StreamItem {
  const StreamMissing(this.n, this.cause);

  final int n;
  final GapCause cause;
}

/// The samples after it start a new measurement (it comes after the
/// missing samples).
final class StreamNewMeasurement extends StreamItem {
  const StreamNewMeasurement();
}

/// The last [n] samples given were taken while a lead was coming off.
final class StreamLeadOffBack extends StreamItem {
  const StreamLeadOffBack(this.n);

  final int n;
}

/// The ECG stopped now, and why.
final class StreamStopped extends StreamItem {
  const StreamStopped(this.cause);

  final GapCause cause;
}

/// Python's round() to an int, as munji-ai rounds: a value halfway between
/// two integers goes to the even one (Dart's round() goes away from zero).
/// Exact: x - floor(x) is exact for a double.
int pyRound(double x) {
  if (!x.isFinite) throw ArgumentError('round of $x');
  final f = x.floorToDouble();
  final d = x - f;
  return (d > 0.5 || (d == 0.5 && f % 2 != 0) ? f + 1 : f).toInt();
}

/// The app's reading of the patch's Bluetooth, the team's rule of
/// 16 December 2026: munji_ai/inference/ble_packets.py, PacketStream, line
/// for line. Each input takes the phone's clock [t] in seconds and returns
/// the [StreamItem]s it makes, in order.
///
/// - d = (sequence - last) mod 65536: 1 the next packet (65535 then 0 is
///   1), 0 the same packet again (ignored), 2 or more d - 1 packets lost.
/// - A new measurement when, since the last packet, a lead off was
///   confirmed or a status came with streaming off; or, on the first
///   packet of a new connection, when the jump differs from the clock by
///   more than [clockMarginS]. Then the clock gives the gap.
/// - Within one connection the sequence is trusted and the clock not read.
/// - The last sequence number is not reset by a new connection.
/// - Why it stopped: a cause the patch gave (patch, intended) wins over the
///   link; the newest such wins.
class PacketStream {
  /// One packet: 8 samples at 250 samples/s (ble_packets.PERIOD_S).
  static const double periodS = 0.032;

  /// CLOCK_MARGIN_S in ble_packets.py, the team's number: the shortest lead
  /// off takes more than 30 s.
  static const double clockMarginS = 2.0;

  /// LEAD_CONFIRM_SEC in ble_packets.py: the patch confirms a lead off 1 s
  /// after it sees it.
  static const double leadConfirmSec = 1.0;

  /// The sequence number's turn (ble_packets.SEQUENCE_MOD).
  static const int sequenceMod = 1 << 16;

  /// The status byte's bits (ble_packets.STATUS_BITS; DeviceConfig's notes
  /// on the status characteristic say the same).
  static const int chargingBit = 0, switchedOffBit = 2, streamingBit = 4;

  int? _lastSeq;
  double? _lastT;
  bool? _leadOff;
  bool _newConnection = false;
  GapCause? _stopped;
  bool _new = false;
  final Map<String, int> _counts = {
    'packets': 0,
    'duplicates': 0,
    'lost_packets': 0,
    'gaps': 0,
    'new_measurements': 0,
  };

  /// The stream's counts, named as ble_packets.py names them.
  Map<String, int> get counts => Map.unmodifiable(_counts);

  /// The last packet's sequence number (last_seq).
  int? get lastSeq => _lastSeq;

  /// Why the ECG stopped since the last packet, if it did (_stopped).
  GapCause? get stoppedCause => _stopped;

  /// A lead off or streaming off since the last packet (_new).
  bool get newPending => _new;

  List<StreamItem> connected(double t) {
    _newConnection = true;
    return const [];
  }

  List<StreamItem> disconnected(double t) => _stop(GapCause.bluetooth);

  /// The LEAD characteristic's byte: [DeviceConfig.leadOffAny] is a lead
  /// off (bit 3, ble_packets.LEAD_OFF_BIT).
  List<StreamItem> lead(int byte, double t) {
    final off = byte & DeviceConfig.leadOffAny != 0;
    final was = _leadOff;
    _leadOff = off;
    if (!off || was == true) return const [];
    _new = true;
    return [
      StreamLeadOffBack(pyRound(leadConfirmSec * DeviceConfig.sampleRateHz)),
      ..._stop(GapCause.patch),
    ];
  }

  /// The patch's status byte (every 2 s, also with no ECG).
  List<StreamItem> status(int byte, double t) {
    if (_bit(byte, streamingBit)) return const [];
    _new = true;
    final intended = _bit(byte, chargingBit) || _bit(byte, switchedOffBit);
    return _stop(intended ? GapCause.intended : GapCause.patch);
  }

  /// One notification: exactly one packet, read by the app's parser
  /// ([EcgPacket.unpack]) and scaled as [AiInput] scales it.
  List<StreamItem> packet(List<int> data, double t) {
    final u = data.length == DeviceConfig.expectedPacketBytes
        ? EcgPacket.unpack(data)
        : null;
    if (u == null) {
      throw ArgumentError('one packet a notification: ${data.length} bytes');
    }
    final seq = u.sequence;
    final mv = Float64List(u.samples.length);
    for (var i = 0; i < mv.length; i++) {
      mv[i] = u.samples[i] * AiInput.mvPerCount;
    }
    final out = <StreamItem>[];
    final last = _lastSeq;
    if (last != null) {
      final d = (seq - last) % sequenceMod;
      final dt = t - _lastT!;
      final isNew =
          _new || (_newConnection && (d * periodS - dt).abs() > clockMarginS);
      if (d == 0 && !isNew) {
        _counts['duplicates'] = _counts['duplicates']! + 1;
        _newConnection = false;
        return const [];
      }
      final int lost;
      final cause = _stopped ?? GapCause.bluetooth;
      if (isNew) {
        lost = math.max(0, pyRound(dt / periodS) - 1);
        _counts['new_measurements'] = _counts['new_measurements']! + 1;
      } else {
        lost = d - 1;
      }
      if (lost != 0) {
        _counts['lost_packets'] = _counts['lost_packets']! + lost;
        _counts['gaps'] = _counts['gaps']! + 1;
        out.add(StreamMissing(lost * DeviceConfig.samplesPerPacket, cause));
      }
      if (isNew) out.add(const StreamNewMeasurement());
    }
    _lastSeq = seq;
    _lastT = t;
    _newConnection = _new = false;
    _stopped = null;
    _counts['packets'] = _counts['packets']! + 1;
    out.add(StreamSamples(mv, _leadOff));
    return out;
  }

  /// The ECG stopped: a cause the patch gave wins over the link; the newest
  /// such wins. An item only when the cause changes.
  List<StreamItem> _stop(GapCause cause) {
    final before = _stopped;
    if (cause != GapCause.bluetooth || _stopped == null) _stopped = cause;
    return _stopped != before ? [StreamStopped(_stopped!)] : const [];
  }

  static bool _bit(int byte, int n) => (byte >> n) & 1 == 1;
}
