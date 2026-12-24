/**
 * The recording trigger against the Firestore and Storage emulators: the
 * real onRecordingUploaded, given the finalize event of a file the test
 * uploaded.
 *
 *   cd munji-backend2
 *   npm run test:recordings
 *
 * which wraps this file in `firebase emulators:exec --only firestore,storage`.
 */
process.env.GCLOUD_PROJECT = process.env.GCLOUD_PROJECT || 'munji-dev';
if (!process.env.FIRESTORE_EMULATOR_HOST || !process.env.FIREBASE_STORAGE_EMULATOR_HOST) {
  throw new Error('Run through `npm run test:recordings` so the emulators are up.');
}

const { db, storage, admin, Timestamp } = require('../src/admin');
const recordings = require('../src/recordings');
const { buildRecording } = require('../src/ecgFormat');

const BUCKET = 'munji-dev.firebasestorage.app';
const P = 'p_patient';
const EVENT_ID = '0123456789abcdef0123456789abcdef';
const bucket = storage.bucket(BUCKET);

const wave = (n) => Array.from({ length: n }, (_, i) => Math.round(1000 * Math.sin(i / 10)));

// n samples, [gapFrom, gapTo) missing (Bluetooth), a lead off in the second
// before the gap, leads on elsewhere.
function strip({ n = 15000, gapFrom = 5000, gapTo = 5250, complete = true } = {}) {
  const s = wave(n).map((v, i) => (i >= gapFrom && i < gapTo ? null : v));
  const f = s.map((v, i) => (v === null ? 2 : i >= gapFrom - 250 && i < gapFrom ? 1 : 0));
  return buildRecording({ samples: s, flags: f, complete, startedAtMs: Date.now() - 60_000 });
}

const STRIP_META = Object.freeze({
  kind: 'event', eventId: EVENT_ID, alertKind: 'VF/VT', tier: 'emergent',
  modelVersion: 'shockable-1.4.2', avgHr: '182', deviceSerial: 'SN-0001', firmware: '2.1.0'
});

/** Uploads `buffer` as recording `id`, then runs the trigger on it. */
async function upload(id, buffer, metadata) {
  const name = `patients/${P}/recordings/${id}.ecg`;
  await bucket.file(name).save(buffer, { contentType: 'application/octet-stream', metadata: { metadata } });
  await recordings.onRecordingUploaded.run({ data: { name, bucket: BUCKET, metadata } });
  return name;
}

const recording = (id) => db.doc(`users/${P}/recordings/${id}`).get();
const alertDoc = () => db.doc(`users/${P}/events/${EVENT_ID}`);
const fileExists = async (name) => (await bucket.file(name).exists())[0];

async function wipe() {
  await db.recursiveDelete(db.collection('users'));
  await bucket.deleteFiles({ force: true }).catch(() => {});
}

beforeEach(wipe);

afterAll(async () => {
  await wipe();
  await admin.app().delete();
});

// ── R1, R1b, R2: valid strips ──

test('R1: a 60 s strip with a gap and flags gets its document', async () => {
  const name = await upload('strip_0000000001', strip(), STRIP_META);
  const d = (await recording('strip_0000000001')).data();

  expect(d).toMatchObject({
    kind: 'event',
    eventId: EVENT_ID,
    durationSec: 60,
    complete: true,
    missingSamples: 250,
    resultCode: 'VF/VT',
    resultTier: 'emergent',
    modelVersion: 'shockable-1.4.2',
    sampleRateHz: 250,
    storagePath: name,
    avgHr: 182,
    deviceSerial: 'SN-0001',
    firmware: '2.1.0',
    saved: false
  });
  expect(d.startedAt).toBeInstanceOf(Timestamp);
  expect(d.createdAt).toBeInstanceOf(Timestamp);
  expect(d).not.toHaveProperty('confidence');
  expect(await fileExists(name)).toBe(true);
});

test.each([
  ['an unknown tier', { tier: 'critical' }, 'resultTier'],
  ['tier tech (no strip is saved for it)', { tier: 'tech' }, 'resultTier'],
  ['an alertKind with symbols', { alertKind: 'VF<script>' }, 'resultCode'],
  ['an alertKind with two slashes', { alertKind: 'VF/VT/X' }, 'resultCode'],
  ['an alertKind too long', { alertKind: 'A'.repeat(33) }, 'resultCode'],
  ['a modelVersion with spaces', { modelVersion: 'model 1' }, 'modelVersion']
])('R1b: a strip with %s is kept, that field null', async (_, bad, field) => {
  const name = await upload('strip_0000000002', strip(), { ...STRIP_META, ...bad });
  const d = (await recording('strip_0000000002')).data();
  expect(d[field]).toBeNull();
  expect(d.durationSec).toBe(60);
  expect(await fileExists(name)).toBe(true);
});

test('R1b: a strip with no model metadata at all is kept, all three null', async () => {
  await upload('strip_0000000003', strip(), { kind: 'event', eventId: EVENT_ID });
  const d = (await recording('strip_0000000003')).data();
  expect(d).toMatchObject({ resultCode: null, resultTier: null, modelVersion: null });
});

test('R2: a short strip (wear ended, 37 s) keeps its real length', async () => {
  await upload('strip_0000000004', strip({ n: 9250, complete: false }), STRIP_META);
  const d = (await recording('strip_0000000004')).data();
  expect(d).toMatchObject({ durationSec: 37, complete: false, missingSamples: 250 });
});

// ── R3: invalid strips are deleted ──

test.each([
  ['a length that does not match', () => strip().subarray(0, 45031), STRIP_META],
  ['its flags missing', () => strip().subarray(0, 32 + 2 * 15000), STRIP_META],
  ['format version 1', () => buildRecording({ samples: wave(15000), startedAtMs: Date.now() }), STRIP_META],
  ['more than 60 s', () => strip({ n: 15001 }), STRIP_META],
  ['a missing sample filled in', () => { const b = strip(); b.writeInt16LE(0, 32 + 2 * 5100); return b; }, STRIP_META],
  ['an eventId of the wrong shape', () => strip(), { ...STRIP_META, eventId: 'not-an-event-id' }],
  ['no eventId', () => strip(), { kind: 'event' }]
])('R3: a strip with %s is deleted, no document', async (_, make, meta) => {
  await alertDoc().set({ kind: 'VF/VT', status: 'sent' });
  const name = await upload('strip_0000000005', make(), meta);
  expect((await recording('strip_0000000005')).exists).toBe(false);
  expect(await fileExists(name)).toBe(false);
  expect((await alertDoc().get()).get('stripId')).toBeUndefined();
});

// ── R4: the manual recording, as before ──

test('R4: a manual recording gets exactly the fields it had before', async () => {
  const buffer = buildRecording({ samples: wave(7500), startedAtMs: Date.now() - 60_000 });
  const name = await upload('rec_00000000001', buffer,
    { kind: 'manual', avgHr: '72', rmssd: '41.27', deviceSerial: 'SN-0001', firmware: '2.1.0',
      alertKind: 'VF/VT', tier: 'emergent', modelVersion: 'm1', eventId: EVENT_ID });
  const d = (await recording('rec_00000000001')).data();

  expect(Object.keys(d).sort()).toEqual([
    'avgHr', 'createdAt', 'deviceSerial', 'durationSec', 'eventId', 'firmware', 'kind',
    'modelVersion', 'resultCode', 'resultTier', 'rmssd', 'sampleRateHz', 'saved',
    'startedAt', 'storagePath', 'uvPerLsb'
  ]);
  expect(d).toMatchObject({
    kind: 'manual', eventId: null, durationSec: 30, sampleRateHz: 250, uvPerLsb: 1.5258789,
    storagePath: name, avgHr: 72, rmssd: 41.3, resultCode: null, resultTier: null,
    modelVersion: null, saved: false
  });
});

test('R4: a manual recording in format version 2 is deleted', async () => {
  const buffer = buildRecording({ samples: wave(7500), flags: new Array(7500).fill(0), startedAtMs: Date.now() });
  const name = await upload('rec_00000000002', buffer, { kind: 'manual' });
  expect((await recording('rec_00000000002')).exists).toBe(false);
  expect(await fileExists(name)).toBe(false);
});

// ── R7, R8: the strip and its alert ──

test('R7: the alert is there first, so the strip writes stripId into it', async () => {
  await alertDoc().set({ kind: 'VF/VT', tier: 'emergent', status: 'sent' });
  await upload('strip_0000000007', strip(), STRIP_META);
  const a = (await alertDoc().get()).data();
  expect(a.stripId).toBe('strip_0000000007');
  expect(a.status).toBe('sent');                     // nothing else touched
});

test('R8: the strip comes first: its document is saved, no alert is made', async () => {
  await upload('strip_0000000008', strip(), STRIP_META);
  expect((await recording('strip_0000000008')).get('eventId')).toBe(EVENT_ID);
  expect((await alertDoc().get()).exists).toBe(false);
});

test('a second strip for the same alert does not replace the first', async () => {
  await alertDoc().set({ status: 'sent' });
  await upload('strip_0000000009', strip(), STRIP_META);
  await upload('strip_0000000010', strip({ n: 9000, complete: false }), STRIP_META);
  expect((await alertDoc().get()).get('stripId')).toBe('strip_0000000009');
  expect((await recording('strip_0000000010')).exists).toBe(true);
});

test('the document is already there (ALREADY_EXISTS): the run still links the alert', async () => {
  // the first run created the document; the alert came after it
  const name = await upload('strip_0000000011', strip(), STRIP_META);
  const first = (await recording('strip_0000000011')).get('createdAt').toMillis();
  await alertDoc().set({ status: 'sent' });
  expect((await alertDoc().get()).get('stripId')).toBeUndefined();

  await recordings.onRecordingUploaded.run({ data: { name, bucket: BUCKET, metadata: STRIP_META } });

  expect((await alertDoc().get()).get('stripId')).toBe('strip_0000000011');
  expect((await recording('strip_0000000011')).get('createdAt').toMillis()).toBe(first);
  const all = await db.collection(`users/${P}/recordings`).get();
  expect(all.size).toBe(1);
});

test('the trigger is not retried by the platform', () => {
  expect(recordings.onRecordingUploaded.__endpoint.eventTrigger.retry).toBe(false);
});

// ── recordingsCount: manual recordings only ──

const counts = async () =>
  (await db.collection(`users/${P}/daily`).get()).docs.map((d) => d.get('recordingsCount'));
const manual = () => buildRecording({ samples: wave(7500), startedAtMs: Date.now() - 60_000 });

test('recordingsCount counts manual recordings, not strips', async () => {
  await upload('strip_0000000012', strip(), STRIP_META);
  expect(await counts()).toEqual([]);                // a strip alone makes no count

  await upload('rec_00000000012', manual(), { kind: 'manual' });
  await upload('strip_0000000013', strip(), STRIP_META);
  expect(await counts()).toEqual([1]);
});

test('deleting a strip leaves the count, deleting a manual recording lowers it', async () => {
  const rec = await upload('rec_00000000013', manual(), { kind: 'manual' });
  const stripName = await upload('strip_0000000014', strip(), STRIP_META);
  expect(await counts()).toEqual([1]);

  await recordings.onRecordingDeleted.run({ data: { name: stripName, bucket: BUCKET } });
  expect((await recording('strip_0000000014')).exists).toBe(false);
  expect(await counts()).toEqual([1]);

  await recordings.onRecordingDeleted.run({ data: { name: rec, bucket: BUCKET } });
  expect(await counts()).toEqual([0]);
});

// ── retention ──

test('an unsaved strip is purged after 90 days, file first', async () => {
  const name = await upload('strip_0000000015', strip(), STRIP_META);
  const created = (await recording('strip_0000000015')).get('createdAt').toMillis();

  expect(await recordings.purgeExpiredRecordings({ nowMs: created + 89 * 86400_000, bucketName: BUCKET })).toBe(0);
  expect(await recordings.purgeExpiredRecordings({ nowMs: created + 91 * 86400_000, bucketName: BUCKET })).toBe(1);
  expect((await recording('strip_0000000015')).exists).toBe(false);
  expect(await fileExists(name)).toBe(false);
});
