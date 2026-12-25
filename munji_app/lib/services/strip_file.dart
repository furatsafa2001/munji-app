import 'dart:convert';
import 'dart:typed_data';

import '../ai/ai_input.dart';
import 'device_config.dart';

/// The .ecg file of an alert strip: format version 2, written from the
/// strip file the outbox saved (DirOutboxFiles.saveStrip). The server reads
/// it back in `onRecordingUploaded` and checks every byte.
///
/// Keep in step with ecgFormat.js (munji-backend2/functions/src): a change
/// here is a change there, and a format version bump. Its table:
///
///   offset    field         type          value
///   0         magic         4 bytes       "MUNJ"
///   4         version       uint16        2
///   6         sampleRateHz  uint16        250
///   8         uvPerLsb      float32       1.5258789 (firmware constant)
///   12        sampleCount   uint32        N, 1 to 15000 (60 s x 250)
///   16        startedAtMs   int64         the strip's first sample (even a
///                                         missing one), UTC epoch ms
///   24        complete      uint8         1 the whole window, 0 the wear
///                                         ended before the window's end
///   25        reserved      7 bytes       zero
///   32        samples       N x int16 LE  raw device values; -32768 marks a
///                                         missing sample
///   32 + 2N   flags         N x int8      one per sample, AiTimeline.flags:
///                                         -1 lead not reported, 0 leads on,
///                                         1 a lead off (present samples);
///                                         2 Bluetooth, 3 patch, 4 intended
///                                         (missing samples, GapCause.code)
///
///   size = 32 + 3N bytes exactly; 45,032 at 60 s.
///
/// A sample is -32768 exactly when its flag is 2, 3 or 4. The timeline's mV
/// go back to counts with round(mv / AiInput.mvPerCount), which gives every
/// int16 count back exactly. A real count of -32768 (a saturated signal) is
/// written -32767, one count (1.5 uV) away, so it never reads as missing.
///
/// startedAtMs is the saved file's `wall`: for a strip, AiReceived.wall is
/// AiService.wallOf of the strip's serviceT, the time of its first sample.
abstract final class StripFile {
  static const int version = 2;
  static const int headerBytes = 32;
  static const int missingSample = -32768;

  /// ecgFormat.js MAX_STRIP_SAMPLES: 60 s at 250 Hz.
  static const int maxSamples = 60 * DeviceConfig.sampleRateHz;

  static const _presentFlags = {-1, 0, 1};
  static const _missingFlags = {2, 3, 4};

  /// The count of a present sample of [mv] mV, or null if it is not an
  /// int16 (outside -32768 to 32767, or not a finite number). -32768 comes
  /// back as -32767.
  static int? countOf(double mv) {
    if (!mv.isFinite) return null;
    final c = (mv / AiInput.mvPerCount).round();
    if (c < -32768 || c > 32767) return null;
    return c == missingSample ? missingSample + 1 : c;
  }

  /// The file of a saved strip (DirOutboxFiles.saveStrip's JSON): its `mv`
  /// (float64 LE, base64), `flags` (int8, base64), `wall` (ms) and
  /// `complete`.
  static StripWrite fromSaved(Map<String, Object?> saved) {
    final Float64List mv;
    final Int8List flags;
    switch (saved) {
      case {
        'mv': final String mv64,
        'flags': final String flags64,
        'wall': final int wall,
        'complete': final bool complete,
      }:
        try {
          final mvBytes = base64Decode(mv64);
          if (mvBytes.length % 8 != 0) return const StripRefused('unreadable');
          final d = ByteData.sublistView(mvBytes);
          mv = Float64List(mvBytes.length ~/ 8);
          for (var i = 0; i < mv.length; i++) {
            mv[i] = d.getFloat64(i * 8, Endian.little);
          }
          flags = Int8List.fromList(
            Int8List.sublistView(base64Decode(flags64)),
          );
        } on FormatException {
          return const StripRefused('unreadable');
        }
        return write(
          mv: mv,
          flags: flags,
          startedAtMs: wall,
          complete: complete,
        );
      default:
        return const StripRefused('unreadable');
    }
  }

  /// The bytes of a strip, or why there are none. [mv]: NaN where missing.
  static StripWrite write({
    required Float64List mv,
    required Int8List flags,
    required int startedAtMs,
    required bool complete,
  }) {
    final n = mv.length;
    if (flags.length != n) return const StripRefused('bad-length');
    if (n == 0 || n > maxSamples) {
      return const StripRefused('bad-sample-count');
    }

    final out = ByteData(headerBytes + 3 * n);
    const magic = 'MUNJ';
    for (var i = 0; i < 4; i++) {
      out.setUint8(i, magic.codeUnitAt(i));
    }
    out.setUint16(4, version, Endian.little);
    out.setUint16(6, DeviceConfig.sampleRateHz, Endian.little);
    out.setFloat32(8, DeviceConfig.uvPerLsb, Endian.little);
    out.setUint32(12, n, Endian.little);
    out.setInt64(16, startedAtMs, Endian.little);
    out.setUint8(24, complete ? 1 : 0);
    // 25 to 31: reserved, zero (ByteData starts zeroed).

    final flagsAt = headerBytes + 2 * n;
    for (var i = 0; i < n; i++) {
      final f = flags[i];
      final v = mv[i];
      final int count;
      if (_missingFlags.contains(f)) {
        if (!v.isNaN) return const StripRefused('bad-missing');
        count = missingSample;
      } else if (_presentFlags.contains(f)) {
        if (v.isNaN) return const StripRefused('bad-missing');
        final c = countOf(v);
        if (c == null) return const StripRefused('bad-range');
        count = c;
      } else {
        return const StripRefused('bad-flag');
      }
      out.setInt16(headerBytes + 2 * i, count, Endian.little);
      out.setInt8(flagsAt + i, f);
    }
    return StripBytes(out.buffer.asUint8List());
  }
}

/// [StripFile]'s answer: the bytes, or a fixed reason code.
sealed class StripWrite {
  const StripWrite();
}

final class StripBytes extends StripWrite {
  const StripBytes(this.bytes);
  final Uint8List bytes;
}

/// [reason] is a fixed code, safe to log: unreadable, bad-length,
/// bad-sample-count, bad-flag, bad-missing or bad-range.
final class StripRefused extends StripWrite {
  const StripRefused(this.reason);
  final String reason;
}
