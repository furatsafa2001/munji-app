import 'dart:math' as math;
import 'dart:typed_data';

import 'device_config.dart';
import 'strip_file.dart';

/// The .ecg file, byte for byte what the backend's ecgFormat.js expects.
/// A change to either side is a format version bump.
///
///   offset  field         type      value
///   0       magic         4 bytes   "MUNJ"
///   4       version       uint16    1
///   6       sampleRateHz  uint16    250
///   8       uvPerLsb      float32   firmware constant
///   12      sampleCount   uint32    durationSec x 250
///   16      startedAtMs   int64     first sample, UTC epoch ms
///   24      reserved      8 bytes   zero
///   32      samples       int16 LE  raw device values, unprocessed
class EcgFile {
  static const headerBytes = 32;
  static const version = 1;

  static Uint8List build({
    required Int16List samples,
    required DateTime startedAt,
    int sampleRateHz = DeviceConfig.sampleRateHz,
    double uvPerLsb = DeviceConfig.uvPerLsb,
  }) {
    final out = ByteData(headerBytes + samples.length * 2);
    const magic = [0x4D, 0x55, 0x4E, 0x4A]; // "MUNJ"
    for (var i = 0; i < 4; i++) {
      out.setUint8(i, magic[i]);
    }
    out.setUint16(4, version, Endian.little);
    out.setUint16(6, sampleRateHz, Endian.little);
    out.setFloat32(8, uvPerLsb, Endian.little);
    out.setUint32(12, samples.length, Endian.little);
    out.setInt64(16, startedAt.toUtc().millisecondsSinceEpoch, Endian.little);
    // 24..31 reserved, already zero
    for (var i = 0; i < samples.length; i++) {
      out.setInt16(headerBytes + i * 2, samples[i], Endian.little);
    }
    return out.buffer.asUint8List();
  }
}

/// Why a capture could not be completed.
enum CaptureFailure {
  /// The patch disconnected during the recording.
  disconnected,

  /// An electrode lost skin contact for too long.
  leadsOff,

  /// Packets stopped arriving.
  signalLost,

  /// Too many packets were dropped over the air for a usable trace.
  tooManyGaps,

  /// The file could not be uploaded.
  uploadFailed,

  /// The server checked the file and refused it.
  rejected,

  /// Recording storage is not set up in this environment yet.
  storageUnavailable,
}

/// Collects exactly [seconds] of ECG from the patch's packets.
///
/// The backend accepts only files with exactly 7500 samples, so the timing
/// of the trace must survive dropped packets. Each packet carries a 16-bit
/// sequence number; a gap is filled by holding the last sample, which keeps
/// every later sample at its true time and shows up as a short flat stretch
/// rather than squeezing the rest of the recording.
///
/// More than 2% filled (about 19 packets in 30 seconds) is too much to call
/// it a real recording, and the capture fails instead.
class CaptureBuffer {
  CaptureBuffer({this.seconds = 30, this.maxFilledFraction = 0.02})
      : samples = Int16List(seconds * DeviceConfig.sampleRateHz);

  final int seconds;
  final double maxFilledFraction;
  final Int16List samples;

  int _count = 0;
  int _filled = 0;
  int? _lastSequence;
  DateTime? _startedAt;
  final _bpms = <double>[];
  final _rrs = <int>[];

  int get total => samples.length;
  int get count => _count;
  bool get isFull => _count >= total;
  double get progress => _count / total;
  int get filledSamples => _filled;
  double get filledFraction => total == 0 ? 0 : _filled / total;
  DateTime? get startedAt => _startedAt;

  /// Remaining whole seconds, for the countdown.
  int get secondsLeft =>
      ((total - _count) / DeviceConfig.sampleRateHz).ceil().clamp(0, seconds);

  /// Mean heart rate over the recording, from the patch's beat detector.
  double? get avgHr {
    if (_bpms.isEmpty) return null;
    return _bpms.reduce((a, b) => a + b) / _bpms.length;
  }

  /// RMSSD over the recording, from the patch's R-to-R intervals, with
  /// premature beats left out (see [rmssdOf]). Null with too few clean
  /// beats to mean anything. This is the only HRV the app shows: measured
  /// at rest, during the guided 30-second recording. Thirty seconds is
  /// "ultra-short" HRV, a fair estimate at rest and less stable than the
  /// standard 5 minutes, and the recording PDF says so.
  double? get rmssd => rmssdOf(_rrs);

  void addBeat(double bpm, {int? rrMs}) {
    if (bpm >= 20 && bpm <= 300) _bpms.add(bpm);
    // same window the firmware accepts
    if (rrMs != null && rrMs >= 250 && rrMs <= 2000) _rrs.add(rrMs);
  }

  /// Fewest intervals that give an RMSSD worth showing: about ten seconds
  /// of beats at a resting rate. RMSSD needs [minIntervals] - 1 clean
  /// successive differences.
  static const minIntervals = 10;

  /// An interval that differs from the previous clean one by more than
  /// this share is treated as a premature beat or an artifact. The same
  /// rule as the live readings screen; a common HRV artifact filter.
  /// Engineering choice, not a clinical threshold.
  static const maxStepFraction = 0.20;

  /// Above this share of rejected intervals the rhythm is too irregular for
  /// RMSSD to mean anything (frequent ectopy, or AF, where variability
  /// comes from the arrhythmia and not from the nervous system), so no
  /// value is given. Engineering choice.
  static const maxRejectedFraction = 0.20;

  /// Root mean square of successive RR differences, in ms, over clean beats
  /// only. A rejected interval breaks the chain, so no difference spans a
  /// premature beat. Pure, so it is tested on its own.
  static double? rmssdOf(List<int> rr) {
    if (rr.length < minIntervals) return null;
    var sum = 0.0;
    var diffs = 0;
    var rejected = 0;
    int? prev;
    for (final x in rr) {
      final plausible = x >= 300 && x <= 2000;
      final steady = prev == null || (x - prev).abs() <= prev * maxStepFraction;
      if (!plausible || !steady) {
        rejected++;
        prev = null;
        continue;
      }
      if (prev != null) {
        final d = (x - prev).toDouble();
        sum += d * d;
        diffs++;
      }
      prev = x;
    }
    if (rejected > rr.length * maxRejectedFraction) return null;
    if (diffs < minIntervals - 1) return null;
    return math.sqrt(sum / diffs);
  }

  /// Returns a failure if this packet makes the recording unusable.
  CaptureFailure? addPacket({
    required int sequence,
    required List<int> packetSamples,
    required DateTime receivedAt,
  }) {
    if (isFull) return null;

    if (_startedAt == null) {
      // the packet arrives after its samples were taken
      final span = Duration(
          microseconds: packetSamples.length * 1000000 ~/ DeviceConfig.sampleRateHz);
      _startedAt = receivedAt.subtract(span);
    }

    final last = _lastSequence;
    if (last != null) {
      final gap = (sequence - last - 1) & 0xFFFF;
      if (gap > 0) {
        // a huge jump is a restart, not a few lost packets
        if (gap > 200) return CaptureFailure.tooManyGaps;
        final hold = _count > 0 ? samples[_count - 1] : 0;
        final n = math.min(gap * DeviceConfig.samplesPerPacket, total - _count);
        for (var i = 0; i < n; i++) {
          samples[_count++] = hold;
        }
        _filled += n;
        if (filledFraction > maxFilledFraction) return CaptureFailure.tooManyGaps;
      }
    }
    _lastSequence = sequence;

    for (final s in packetSamples) {
      if (isFull) break;
      samples[_count++] = s.clamp(-32768, 32767);
    }
    return null;
  }

  Uint8List toFile() {
    assert(isFull, 'capture not finished');
    return EcgFile.build(samples: samples, startedAt: _startedAt!);
  }
}

/// A recording read back from its .ecg file: a manual recording (format
/// version 1) or an alert or example strip (version 2, [StripFile]).
class EcgRecordingData {
  EcgRecordingData({
    required this.startedAt,
    required this.sampleRateHz,
    required this.uvPerLsb,
    required this.samples,
    Int8List? flags,
    this.complete = true,
  }) : flags = flags ?? Int8List(0);

  final DateTime startedAt;
  final int sampleRateHz;
  final double uvPerLsb;

  /// Raw counts. In a version 2 file, -32768 where a sample is missing:
  /// read values through [mvAt], never from here.
  final Int16List samples;

  /// One per sample in a version 2 file (StripFile's table: -1 lead not
  /// reported, 0 leads on, 1 a lead off, 2 to 4 missing); empty for
  /// version 1.
  final Int8List flags;

  /// Version 2: false when the wear ended before the strip's window did.
  /// Always true for version 1.
  final bool complete;

  Duration get duration =>
      Duration(milliseconds: samples.length * 1000 ~/ sampleRateHz);

  /// No value at [i]: the signal did not reach the phone. Only a version 2
  /// file has missing samples; in version 1 every count is a value.
  bool isMissing(int i) => flags.isNotEmpty && flags[i] >= 2;

  /// A lead was off at [i] (the sample is there but not to be trusted).
  bool isLeadOff(int i) => flags.isNotEmpty && flags[i] == 1;

  /// Whether any sample is missing or has a lead off.
  bool get hasGapsOrLeadOff {
    for (final f in flags) {
      if (f >= 1) return true;
    }
    return false;
  }

  /// The sample in mV, or NaN where it is missing.
  double mvAt(int i) => isMissing(i) ? double.nan : samples[i] * uvPerLsb / 1000;

  /// Parses bytes written by [EcgFile.build] (or the backend's
  /// buildRecording), version 1, or by [StripFile.write], version 2.
  /// Returns null for anything that is not a valid file.
  static EcgRecordingData? parse(Uint8List bytes) {
    if (bytes.length < EcgFile.headerBytes) return null;
    final d = ByteData.sublistView(bytes);
    if (String.fromCharCodes(bytes.sublist(0, 4)) != 'MUNJ') return null;
    final version = d.getUint16(4, Endian.little);
    if (version == StripFile.version) return _parseStrip(bytes, d);
    if (version != EcgFile.version) return null;
    final rate = d.getUint16(6, Endian.little);
    final scale = d.getFloat32(8, Endian.little);
    final count = d.getUint32(12, Endian.little);
    final startMs = d.getInt64(16, Endian.little);
    if (rate == 0 || bytes.length != EcgFile.headerBytes + count * 2) return null;
    final samples = Int16List(count);
    for (var i = 0; i < count; i++) {
      samples[i] = d.getInt16(EcgFile.headerBytes + i * 2, Endian.little);
    }
    return EcgRecordingData(
      startedAt: DateTime.fromMillisecondsSinceEpoch(startMs, isUtc: true),
      sampleRateHz: rate,
      uvPerLsb: scale,
      samples: samples,
    );
  }

  /// Version 2, with the checks ecgFormat.js validateStrip makes on the
  /// content: the exact size for its count, a known flag on every sample,
  /// and -32768 exactly where the flag says missing.
  static EcgRecordingData? _parseStrip(Uint8List bytes, ByteData d) {
    final rate = d.getUint16(6, Endian.little);
    final scale = d.getFloat32(8, Endian.little);
    final count = d.getUint32(12, Endian.little);
    final startMs = d.getInt64(16, Endian.little);
    final completeByte = d.getUint8(24);
    if (rate == 0 || count < 1 || count > StripFile.maxSamples) return null;
    if (bytes.length != StripFile.headerBytes + count * 3) return null;
    if (completeByte > 1) return null;
    final samples = Int16List(count);
    final flags = Int8List(count);
    final flagsAt = StripFile.headerBytes + count * 2;
    for (var i = 0; i < count; i++) {
      final s = d.getInt16(StripFile.headerBytes + i * 2, Endian.little);
      final f = d.getInt8(flagsAt + i);
      if (f < -1 || f > 4) return null;
      if ((s == StripFile.missingSample) != (f >= 2)) return null;
      samples[i] = s;
      flags[i] = f;
    }
    return EcgRecordingData(
      startedAt: DateTime.fromMillisecondsSinceEpoch(startMs, isUtc: true),
      sampleRateHz: rate,
      uvPerLsb: scale,
      samples: samples,
      flags: flags,
      complete: completeByte == 1,
    );
  }
}
