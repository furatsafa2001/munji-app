/**
 * Example strips (task R3) on a fake Firestore and Storage, no emulator:
 * the upload trigger and the purge. Each test says what it expects, written
 * before its first run, and what the run gave.
 */

jest.mock('../src/admin', () => {
  const { FakeFirestore, FakeStorage, FieldValue, Timestamp } = require('./fakeFirestore');
  return {
    admin: {},
    db: new FakeFirestore(),
    storage: new FakeStorage(),
    FieldValue,
    Timestamp,
    ECG_BUCKET: 'test-bucket'
  };
});

const fs = require('fs');
const path = require('path');

const admin = require('../src/admin');
const { SERVER_TIME, Timestamp } = require('./fakeFirestore');
const { validateRecording, RETENTION_DAYS } = require('../src/ecgFormat');
const { onRecordingUploaded, purgeExpiredRecordings } = require('../src/recordings');
const { DAILY_RETENTION_MS } = require('../src/summaries');
const { DAY_MS } = require('../src/riyadh');

const P = 'p_patient';
const SESSION = '0123456789abcdef0123456789abcdef';
const BUCKET = 'test-bucket';
const FIXTURE_START = 1798200000000;  // the fixture's startedAtMs
const fixture = () => fs.readFileSync(path.join(__dirname, 'fixtures', 'strip_v2_fixture.ecg'));

// recordings.js took db and storage from admin.js when it loaded: each test
// empties those fakes, it does not replace them.
function reset() {
  const { db: d, storage: s } = admin;
  d.data.clear();
  d.writes.length = 0;
  d.reads.length = 0;
  d.transactions = 0;
  s.files.clear();
  s.deleted.length = 0;
  return { d, s };
}

async function upload(name, metadata) {
  const { d, s } = reset();
  s.files.set(`${BUCKET}/${name}`, fixture());
  await onRecordingUploaded.run({ data: { name, bucket: BUCKET, metadata } });
  return { d, s };
}

test('E1 an example strip: validated, stored with its wear and kind, no alert link', async () => {
  // Expected (before the first run): the R2 fixture's bytes (1,000 samples,
  // version 2) pass validateRecording with kind 'example' a minute after its
  // start. Uploaded with metadata kind example, sessionId, exampleKind PVC,
  // modelVersion: its recording has kind example, sessionId, exampleKind
  // PVC, modelVersion, eventId null, resultCode and resultTier null,
  // complete false, missingSamples 150, durationSec 4, saved false; the file
  // is kept; nothing reads or writes users/p_patient/events (no
  // linkStripToAlert, no transaction) and no daily document is written. The
  // same file with a sessionId of 31 hex, or with exampleKind 'sinus', is
  // deleted and gets no document.
  // Result: as expected, first run (25 Dec 2026).
  jest.spyOn(Date, 'now').mockReturnValue(FIXTURE_START + 60000);
  try {
    const check = validateRecording({ buffer: fixture(), kind: 'example', nowMs: FIXTURE_START + 60000 });
    expect(check.ok).toBe(true);
    expect(check.header.version).toBe(2);

    const id = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
    const name = `patients/${P}/recordings/${id}.ecg`;
    const meta = { kind: 'example', sessionId: SESSION, exampleKind: 'PVC', modelVersion: 'munji-ai-4da96f1' };
    const { d, s } = await upload(name, meta);

    const doc = d.data.get(`users/${P}/recordings/${id}`);
    expect(doc).toBeDefined();
    expect(doc.kind).toBe('example');
    expect(doc.sessionId).toBe(SESSION);
    expect(doc.exampleKind).toBe('PVC');
    expect(doc.modelVersion).toBe('munji-ai-4da96f1');
    expect(doc.eventId).toBeNull();
    expect(doc.resultCode).toBeNull();
    expect(doc.resultTier).toBeNull();
    expect(doc.complete).toBe(false);
    expect(doc.missingSamples).toBe(150);
    expect(doc.durationSec).toBe(4);
    expect(doc.saved).toBe(false);
    expect(doc.createdAt).toBe(SERVER_TIME);
    expect(doc.startedAt.toMillis()).toBe(FIXTURE_START);
    expect(s.deleted).toEqual([]);
    expect([...d.reads, ...d.writes.map((w) => w.path)].filter((p) => p.includes('/events/'))).toEqual([]);
    expect(d.transactions).toBe(0);
    expect(d.writes).toEqual([{ op: 'create', path: `users/${P}/recordings/${id}` }]);

    for (const bad of [{ ...meta, sessionId: SESSION.slice(1) }, { ...meta, exampleKind: 'sinus' }]) {
      const r = await upload(name, bad);
      expect(r.s.deleted).toEqual([name]);
      expect(r.d.writes).toEqual([]);
    }
  } finally {
    Date.now.mockRestore();
  }
});

test('E2 the purge: alert strips at 90 days, example strips at 2 years', async () => {
  // Expected (before the first run): with unsaved recordings, an event 91
  // days old, a manual 91 days old, an example 91 days old, an example 2
  // years and a day old, and a saved example 3 years old: the event, the
  // manual and the 2-years-and-a-day example are deleted (file, then
  // document); the 91-day example and the saved one are kept. 3 purged.
  // Result: as expected, first run (25 Dec 2026).
  const { d, s } = reset();
  const now = FIXTURE_START;
  const put = (id, kind, ageMs, saved = false) => {
    const storagePath = `patients/${P}/recordings/${id}.ecg`;
    s.files.set(`${BUCKET}/${storagePath}`, Buffer.alloc(1));
    d.data.set(`users/${P}/recordings/${id}`, {
      kind, saved, storagePath, createdAt: Timestamp.fromMillis(now - ageMs)
    });
  };
  put('event91', 'event', 91 * DAY_MS);
  put('manual91', 'manual', 91 * DAY_MS);
  put('example91', 'example', 91 * DAY_MS);
  put('exampleOld', 'example', DAILY_RETENTION_MS + DAY_MS);
  put('exampleSaved', 'example', 3 * 365 * DAY_MS, true);
  expect(RETENTION_DAYS).toBe(90);

  const n = await purgeExpiredRecordings({ nowMs: now, bucketName: BUCKET });

  expect(n).toBe(3);
  const left = [...d.data.keys()].map((k) => k.split('/').pop()).sort();
  expect(left).toEqual(['example91', 'exampleSaved']);
  expect(s.deleted.sort()).toEqual([
    `patients/${P}/recordings/event91.ecg`,
    `patients/${P}/recordings/exampleOld.ecg`,
    `patients/${P}/recordings/manual91.ecg`
  ]);
});
