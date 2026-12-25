const fs = require('fs');
const path = require('path');
const {
  buildRecording, validateRecording, parseHeader, expectedBytes, expectedStripBytes,
  HEADER_BYTES, MISSING_SAMPLE
} = require('../src/ecgFormat');

const NOW = Date.UTC(2026, 9, 10, 9, 0, 0);
const samples = (n) => Array.from({ length: n }, (_, i) => Math.round(1000 * Math.sin(i / 10)));
const valid = () => buildRecording({ samples: samples(7500), startedAtMs: NOW - 60_000 });

test('a 30 s manual recording is exactly 15,032 bytes', () => {
  expect(expectedBytes(30)).toBe(15032);
  expect(valid().length).toBe(15032);
});

test('header round-trips', () => {
  const h = parseHeader(valid());
  expect(h.magic).toBe('MUNJ');
  expect(h.version).toBe(1);
  expect(h.sampleRateHz).toBe(250);
  expect(h.sampleCount).toBe(7500);
  expect(h.startedAtMs).toBe(NOW - 60_000);
  expect(h.uvPerLsb).toBeCloseTo(1.5258789, 5);
});

test('samples are signed little-endian int16', () => {
  const buf = buildRecording({ samples: [-1, 32767, -32768], startedAtMs: NOW });
  expect(buf.readInt16LE(HEADER_BYTES)).toBe(-1);
  expect(buf.readInt16LE(HEADER_BYTES + 2)).toBe(32767);
  expect(buf.readInt16LE(HEADER_BYTES + 4)).toBe(-32768);
});

test('valid manual recording passes', () => {
  const r = validateRecording({ buffer: valid(), kind: 'manual', nowMs: NOW });
  expect(r).toMatchObject({ ok: true, durationSec: 30 });
});

test.each([
  ['unknown kind', { kind: 'other' }, 'bad-kind'],
  ['manual kind with 60 s of data', { buffer: buildRecording({ samples: samples(15000), startedAtMs: NOW }) }, 'bad-sample-count'],
  ['truncated file', { buffer: valid().subarray(0, 10000) }, 'bad-size'],
  ['extra bytes', { buffer: Buffer.concat([valid(), Buffer.alloc(2)]) }, 'bad-size'],
  ['tiny file', { buffer: Buffer.alloc(8) }, 'header-missing'],
  ['start in the future', { buffer: buildRecording({ samples: samples(7500), startedAtMs: NOW + 3600_000 }) }, 'bad-start-time'],
  ['start too old', { buffer: buildRecording({ samples: samples(7500), startedAtMs: NOW - 8 * 86400_000 }) }, 'bad-start-time'],
  ['zero scale', { buffer: buildRecording({ samples: samples(7500), startedAtMs: NOW, uvPerLsb: 0 }) }, 'bad-scale']
])('rejects %s', (_, override, reason) => {
  const r = validateRecording({ buffer: valid(), kind: 'manual', nowMs: NOW, ...override });
  expect(r).toEqual({ ok: false, reason });
});

test('rejects wrong magic', () => {
  const buf = valid();
  buf.write('XXXX', 0, 'ascii');
  expect(validateRecording({ buffer: buf, kind: 'manual', nowMs: NOW }).reason).toBe('bad-magic');
});

test('rejects wrong sample rate', () => {
  const buf = valid();
  buf.writeUInt16LE(256, 6);
  expect(validateRecording({ buffer: buf, kind: 'manual', nowMs: NOW }).reason).toBe('bad-sample-rate');
});

// ── version 2: alert strips ──

// n samples; [gapFrom, gapTo) missing (flag 2, Bluetooth), a lead off just
// before the gap (flag 1), the rest leads on (0).
function strip({ n = 15000, gapFrom = 5000, gapTo = 5250, complete = true, startedAtMs = NOW - 60_000 } = {}) {
  const s = samples(n).map((v, i) => (i >= gapFrom && i < gapTo ? null : v));
  const f = s.map((v, i) => (v === null ? 2 : i >= gapFrom - 250 && i < gapFrom ? 1 : 0));
  return buildRecording({ samples: s, flags: f, complete, startedAtMs });
}
const flagAt = (n, i) => HEADER_BYTES + 2 * n + i;

test('a 60 s strip is exactly 45,032 bytes', () => {
  expect(expectedStripBytes(15000)).toBe(45032);
  expect(strip().length).toBe(45032);
});

test('strip header: version 2, complete in byte 24, rest reserved zero', () => {
  const buf = strip({ complete: false, n: 9250 });
  expect(parseHeader(buf)).toMatchObject({ version: 2, sampleCount: 9250, sampleRateHz: 250 });
  expect(buf.readUInt8(24)).toBe(0);
  expect([...buf.subarray(25, 32)].every((b) => b === 0)).toBe(true);
  expect(strip().readUInt8(24)).toBe(1);
});

test('a missing sample is the reserved value, never filled', () => {
  const buf = strip();
  expect(buf.readInt16LE(HEADER_BYTES + 2 * 5000)).toBe(MISSING_SAMPLE);
  expect(buf.readInt16LE(HEADER_BYTES + 2 * 5249)).toBe(-32768);
  expect(buf.readInt8(flagAt(15000, 5000))).toBe(2);
  expect(buf.readInt8(flagAt(15000, 4999))).toBe(1);
});

test('R1: a 60 s strip with a gap and flags passes', () => {
  expect(validateRecording({ buffer: strip(), kind: 'event', nowMs: NOW }))
    .toMatchObject({ ok: true, durationSec: 60, complete: true, missingSamples: 250 });
});

test('R2: a short strip (wear ended) passes at its real length', () => {
  const r = validateRecording({ buffer: strip({ n: 9250, complete: false }), kind: 'event', nowMs: NOW });
  expect(r).toMatchObject({ ok: true, durationSec: 37, complete: false, missingSamples: 250 });
});

test('a strip of one sample, and one with every sample missing, pass', () => {
  const one = buildRecording({ samples: [12], flags: [0], startedAtMs: NOW });
  expect(validateRecording({ buffer: one, kind: 'event', nowMs: NOW })).toMatchObject({ ok: true, durationSec: 0.004 });
  const none = buildRecording({ samples: [null, null], flags: [3, 4], startedAtMs: NOW });
  expect(validateRecording({ buffer: none, kind: 'event', nowMs: NOW })).toMatchObject({ ok: true, missingSamples: 2 });
});

test('R3: an event file in version 1 is rejected', () => {
  const v1 = buildRecording({ samples: samples(15000), startedAtMs: NOW });
  expect(validateRecording({ buffer: v1, kind: 'event', nowMs: NOW })).toEqual({ ok: false, reason: 'bad-version' });
});

test('R4: a manual file in version 2 is rejected', () => {
  const v2 = buildRecording({ samples: samples(7500), flags: new Array(7500).fill(0), startedAtMs: NOW });
  expect(validateRecording({ buffer: v2, kind: 'manual', nowMs: NOW })).toEqual({ ok: false, reason: 'bad-version' });
});

test.each([
  ['flags missing (samples only)', () => strip().subarray(0, HEADER_BYTES + 2 * 15000), 'bad-size'],
  ['one flag short', () => strip().subarray(0, 45031), 'bad-size'],
  ['extra byte', () => Buffer.concat([strip(), Buffer.alloc(1)]), 'bad-size'],
  ['count says more than the file holds', () => { const b = strip({ n: 9000 }); b.writeUInt32LE(9001, 12); return b; }, 'bad-size'],
  ['longer than 60 s', () => strip({ n: 15001 }), 'bad-sample-count'],
  ['zero samples', () => buildRecording({ samples: [], flags: [], startedAtMs: NOW }), 'bad-sample-count'],
  ['version 3', () => { const b = strip(); b.writeUInt16LE(3, 4); return b; }, 'bad-version'],
  ['complete byte not 0 or 1', () => { const b = strip(); b.writeUInt8(2, 24); return b; }, 'bad-complete'],
  ['reserved byte set', () => { const b = strip(); b.writeUInt8(1, 31); return b; }, 'bad-reserved'],
  ['unknown flag', () => { const b = strip(); b.writeInt8(5, flagAt(15000, 10)); return b; }, 'bad-flag'],
  ['missing flag on a present sample', () => { const b = strip(); b.writeInt8(2, flagAt(15000, 10)); return b; }, 'bad-missing'],
  ['reserved value with a present flag', () => { const b = strip(); b.writeInt16LE(-32768, HEADER_BYTES + 20); return b; }, 'bad-missing'],
  ['a missing sample filled in', () => { const b = strip(); b.writeInt16LE(0, HEADER_BYTES + 2 * 5100); return b; }, 'bad-missing'],
  ['wrong sample rate', () => { const b = strip(); b.writeUInt16LE(256, 6); return b; }, 'bad-sample-rate'],
  ['zero scale', () => { const b = strip(); b.writeFloatLE(0, 8); return b; }, 'bad-scale'],
  // 90 days for a strip (RETENTION_DAYS); the manual case above keeps 8 days.
  ['start too old', () => strip({ startedAtMs: NOW - 91 * 86400_000 }), 'bad-start-time'],
  ['tiny file', () => Buffer.alloc(8), 'header-missing']
])('R3: rejects a strip with %s', (_, make, reason) => {
  expect(validateRecording({ buffer: make(), kind: 'event', nowMs: NOW })).toEqual({ ok: false, reason });
});

test('the builder refuses flags that do not match the samples', () => {
  expect(() => buildRecording({ samples: [1, 2], flags: [0], startedAtMs: NOW })).toThrow();
});

// ── the shared fixture: the app's writer makes the same bytes (U1) ──
//
// strip_v2_fixture.ecg: 1,000 samples at 250 Hz, started 1798200000000,
// complete 0, three gaps of 50 missing samples (flags 2, 3 and 4).
// Each case: its expected result, written before the first run, then the
// result.

const FIXTURE_START = 1798200000000;
const fixture = () => fs.readFileSync(path.join(__dirname, 'fixtures', 'strip_v2_fixture.ecg'));
const fixtureFields = {
  ok: true,
  durationSec: 4,
  complete: false,
  missingSamples: 150,
  header: { version: 2, sampleCount: 1000, startedAtMs: FIXTURE_START }
};

test('J1: the fixture passes a minute after its start', () => {
  // Expected: ok true, durationSec 4, complete false, missingSamples 150,
  // version 2, sampleCount 1000, startedAtMs 1798200000000.
  // Result: as expected (25 Dec 2026).
  const r = validateRecording({ buffer: fixture(), kind: 'event', nowMs: FIXTURE_START + 60_000 });
  expect(r).toMatchObject(fixtureFields);
});

test('J2: the fixture passes 89 days after its start', () => {
  // Expected: the same fields as J1 (a strip is accepted up to 90 days).
  // Result: as expected (25 Dec 2026).
  const r = validateRecording({ buffer: fixture(), kind: 'event', nowMs: FIXTURE_START + 89 * 86400_000 });
  expect(r).toMatchObject(fixtureFields);
});

test('J3: the fixture is refused 91 days after its start', () => {
  // Expected: ok false, reason bad-start-time.
  // Result: as expected (25 Dec 2026).
  const r = validateRecording({ buffer: fixture(), kind: 'event', nowMs: FIXTURE_START + 91 * 86400_000 });
  expect(r).toEqual({ ok: false, reason: 'bad-start-time' });
});
