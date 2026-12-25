/**
 * The .ecg file format. The app writes it, the finalize trigger reads it.
 * Keep this file and the Dart writer in step: a change here is a format
 * version bump.
 *
 * Version 1: manual recordings (kind 'manual'), always 30 s.
 *
 *   offset  field         type      value
 *   0       magic         4 bytes   "MUNJ"
 *   4       version       uint16    1
 *   6       sampleRateHz  uint16    250
 *   8       uvPerLsb      float32   1.5258789 (firmware constant)
 *   12      sampleCount   uint32    durationSec x 250
 *   16      startedAtMs   int64     first sample, UTC epoch ms
 *   24      reserved      8 bytes   zero
 *   32      samples       int16 LE  raw device values, unprocessed
 *
 * Version 2: alert strips (kind 'event') and example strips (kind 'example',
 * task R3: the ECG of one kind of ectopy the AI found in a wear, 10 s). The
 * decision layer asks for the
 * ECG from 30 s before an alert to 30 s after it (AiStripOut), so a strip
 * is at most 60 s, shorter when the wear ended or began inside the window,
 * and may have gaps. A gap is marked, never filled.
 *
 *   offset    field         type          value
 *   0         magic         4 bytes       "MUNJ"
 *   4         version       uint16        2
 *   6         sampleRateHz  uint16        250
 *   8         uvPerLsb      float32       1.5258789 (firmware constant)
 *   12        sampleCount   uint32        N, 1 to 15000 (60 s x 250)
 *   16        startedAtMs   int64         the strip's first sample (even a
 *                                         missing one), UTC epoch ms
 *   24        complete      uint8         1 the whole window, 0 the wear
 *                                         ended before the window's end
 *   25        reserved      7 bytes       zero
 *   32        samples       N x int16 LE  raw device values; -32768 marks a
 *                                         missing sample
 *   32 + 2N   flags         N x int8      one per sample, AiTimeline.flags:
 *                                         -1 lead not reported, 0 leads on,
 *                                         1 a lead off (present samples);
 *                                         2 Bluetooth, 3 patch, 4 intended
 *                                         (missing samples, GapCause.code)
 *
 *   size = 32 + 3N bytes exactly; 45,032 at 60 s.
 *
 * A sample is -32768 exactly when its flag is 2, 3 or 4. The writer turns
 * the timeline's mV back into counts with round(mv / AiInput.mvPerCount):
 * that gives every int16 count back exactly (the division alone does not,
 * for about one value in six). A real count of -32768 (a saturated signal)
 * is written as -32767, one count (1.5 uV) away, so it never reads as
 * missing.
 *
 * How old a file may be when it lands (its startedAtMs against the
 * server's clock):
 *   version 1  7 days (MANUAL_MAX_AGE_MS): the offline upload queue's
 *              limit, a number of ours, not a medical one.
 *   version 2  RETENTION_DAYS (90), for an alert strip and an example
 *              strip alike: an alert's ECG is clinical data, and a
 *              phone that was offline for a week must not lose it. 90 days
 *              is how long the server keeps an alert strip nobody saved
 *              (purgeExpiredRecordings in recordings.js), so a strip is
 *              accepted as long as it could have been kept at all. The app
 *              gives up an hour earlier (strip_uploader.dart), the margin
 *              for an upload in flight.
 */

const HEADER_BYTES = 32;
const MAGIC = 'MUNJ';
const FORMAT_VERSION = 1;                     // manual recordings
const STRIP_FORMAT_VERSION = 2;               // alert and example strips
const SAMPLE_RATE_HZ = 250;
// manual: the fixed length. event, example: the longest a strip may be.
const DURATION_BY_KIND = Object.freeze({ manual: 30, event: 60, example: 60 });
const MAX_STRIP_SAMPLES = DURATION_BY_KIND.event * SAMPLE_RATE_HZ;
const MISSING_SAMPLE = -32768;
const PRESENT_FLAGS = Object.freeze([-1, 0, 1]);
const MISSING_FLAGS = Object.freeze([2, 3, 4]);

const DAY_MS = 24 * 60 * 60 * 1000;
// Days the server keeps a recording nobody saved (recordings.js), and the
// oldest an alert strip may be when it lands. One constant for both.
const RETENTION_DAYS = 90;

const MAX_FUTURE_MS = 5 * 60 * 1000;          // phone clock drift we tolerate
const MANUAL_MAX_AGE_MS = 7 * DAY_MS;         // offline upload queue limit
const STRIP_MAX_AGE_MS = RETENTION_DAYS * DAY_MS;

/** Size of a version 1 file. */
function expectedBytes(durationSec) {
  return HEADER_BYTES + durationSec * SAMPLE_RATE_HZ * 2;
}

/** Size of a version 2 file of `sampleCount` samples. */
function expectedStripBytes(sampleCount) {
  return HEADER_BYTES + sampleCount * 3;
}

function parseHeader(buf) {
  if (!Buffer.isBuffer(buf) || buf.length < HEADER_BYTES) return null;
  return {
    magic: buf.toString('ascii', 0, 4),
    version: buf.readUInt16LE(4),
    sampleRateHz: buf.readUInt16LE(6),
    uvPerLsb: buf.readFloatLE(8),
    sampleCount: buf.readUInt32LE(12),
    startedAtMs: Number(buf.readBigInt64LE(16))
  };
}

function badStartTime(h, nowMs, maxAgeMs) {
  return h.startedAtMs > nowMs + MAX_FUTURE_MS || h.startedAtMs < nowMs - maxAgeMs;
}

/** Version 1, unchanged since the manual recording shipped. */
function validateManual(buffer, h, nowMs) {
  const durationSec = DURATION_BY_KIND.manual;
  if (h.version !== FORMAT_VERSION) return { ok: false, reason: 'bad-version' };
  if (h.sampleRateHz !== SAMPLE_RATE_HZ) return { ok: false, reason: 'bad-sample-rate' };
  if (!(h.uvPerLsb > 0 && h.uvPerLsb < 100)) return { ok: false, reason: 'bad-scale' };
  if (h.sampleCount !== durationSec * SAMPLE_RATE_HZ) return { ok: false, reason: 'bad-sample-count' };
  if (buffer.length !== expectedBytes(durationSec)) return { ok: false, reason: 'bad-size' };
  if (badStartTime(h, nowMs, MANUAL_MAX_AGE_MS)) return { ok: false, reason: 'bad-start-time' };
  return { ok: true, durationSec, header: h };
}

/** Version 2: header, exact size, then every sample against its flag. */
function validateStrip(buffer, h, nowMs) {
  if (h.version !== STRIP_FORMAT_VERSION) return { ok: false, reason: 'bad-version' };
  if (h.sampleRateHz !== SAMPLE_RATE_HZ) return { ok: false, reason: 'bad-sample-rate' };
  if (!(h.uvPerLsb > 0 && h.uvPerLsb < 100)) return { ok: false, reason: 'bad-scale' };
  const n = h.sampleCount;
  if (n < 1 || n > MAX_STRIP_SAMPLES) return { ok: false, reason: 'bad-sample-count' };
  if (buffer.length !== expectedStripBytes(n)) return { ok: false, reason: 'bad-size' };

  const completeByte = buffer.readUInt8(24);
  if (completeByte > 1) return { ok: false, reason: 'bad-complete' };
  for (let i = 25; i < HEADER_BYTES; i++) {
    if (buffer[i] !== 0) return { ok: false, reason: 'bad-reserved' };
  }
  if (badStartTime(h, nowMs, STRIP_MAX_AGE_MS)) return { ok: false, reason: 'bad-start-time' };

  const flagsAt = HEADER_BYTES + n * 2;
  let missingSamples = 0;
  for (let i = 0; i < n; i++) {
    const flag = buffer.readInt8(flagsAt + i);
    const missingFlag = MISSING_FLAGS.includes(flag);
    if (!missingFlag && !PRESENT_FLAGS.includes(flag)) return { ok: false, reason: 'bad-flag' };
    const missingSample = buffer.readInt16LE(HEADER_BYTES + i * 2) === MISSING_SAMPLE;
    if (missingSample !== missingFlag) return { ok: false, reason: 'bad-missing' };
    if (missingSample) missingSamples += 1;
  }

  return {
    ok: true,
    durationSec: n / SAMPLE_RATE_HZ,
    complete: completeByte === 1,
    missingSamples,
    header: h
  };
}

/**
 * Returns { ok: true, durationSec, header } (and for a strip also
 * `complete` and `missingSamples`) or { ok: false, reason }.
 * `reason` is a fixed code, safe to log: it never contains signal data.
 */
function validateRecording({ buffer, kind, nowMs }) {
  if (!Object.prototype.hasOwnProperty.call(DURATION_BY_KIND, kind)) {
    return { ok: false, reason: 'bad-kind' };
  }

  const h = parseHeader(buffer);
  if (!h) return { ok: false, reason: 'header-missing' };
  if (h.magic !== MAGIC) return { ok: false, reason: 'bad-magic' };
  return kind === 'manual' ? validateManual(buffer, h, nowMs) : validateStrip(buffer, h, nowMs);
}

/**
 * Builds a file. Used by tests and the seed script; the app has its own Dart
 * writer. Without `flags`, version 1 (manual). With `flags` (one per
 * sample), version 2 (a strip): a `null` sample is written missing.
 */
function buildRecording({ samples, startedAtMs, uvPerLsb = 1.5258789, flags, complete = true }) {
  const strip = flags !== undefined;
  if (strip && flags.length !== samples.length) throw new Error('one flag per sample');

  const buf = Buffer.alloc(strip ? expectedStripBytes(samples.length) : HEADER_BYTES + samples.length * 2);
  buf.write(MAGIC, 0, 'ascii');
  buf.writeUInt16LE(strip ? STRIP_FORMAT_VERSION : FORMAT_VERSION, 4);
  buf.writeUInt16LE(SAMPLE_RATE_HZ, 6);
  buf.writeFloatLE(uvPerLsb, 8);
  buf.writeUInt32LE(samples.length, 12);
  buf.writeBigInt64LE(BigInt(startedAtMs), 16);
  if (strip) buf.writeUInt8(complete ? 1 : 0, 24);
  samples.forEach((s, i) => buf.writeInt16LE(s === null ? MISSING_SAMPLE : s, HEADER_BYTES + i * 2));
  if (strip) {
    const flagsAt = HEADER_BYTES + samples.length * 2;
    flags.forEach((f, i) => buf.writeInt8(f, flagsAt + i));
  }
  return buf;
}

module.exports = {
  HEADER_BYTES,
  MAGIC,
  FORMAT_VERSION,
  STRIP_FORMAT_VERSION,
  SAMPLE_RATE_HZ,
  DURATION_BY_KIND,
  MAX_STRIP_SAMPLES,
  MISSING_SAMPLE,
  RETENTION_DAYS,
  MAX_FUTURE_MS,
  expectedBytes,
  expectedStripBytes,
  parseHeader,
  validateRecording,
  buildRecording
};
