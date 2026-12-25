/**
 * ai_report_save (task R3) on a fake Firestore, no emulator. Each test says
 * what it expects, written before its first run, and what the run gave.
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

const { HttpsError } = require('firebase-functions/v2/https');
const { FakeFirestore, FieldValue, SERVER_TIME, Timestamp } = require('./fakeFirestore');
const { saveAiReport, handleAiReportSave, MAX_JSON_BYTES } = require('../src/aiReports');
const { DAILY_RETENTION_MS } = require('../src/summaries');

const P = 'p_patient';
const P2 = 'p_patient2';
const C = 'c_caregiver';
const SESSION = '0123456789abcdef0123456789abcdef';
const NOW = Date.UTC(2026, 11, 25, 9, 0, 0);
const STARTED = NOW - 3 * 60 * 60 * 1000;
const deps = { Timestamp, FieldValue };

// The 31 keys DecisionLayer.report() always has (decision_layer.dart), as
// jsonEncode gives them.
const REPORT = {
  rhythm_windows: 19, af_windows: 0, af_burden: 0.0, af_minutes: 0.0,
  other_windows: 0, rate_report_windows: 4, no_data_windows: 0,
  lead_off_windows: 0, poor_signal_windows: 0,
  beats: { N: 300, PAC: 2, PVC: 3 }, pac_count: 2,
  pvc_burden: { peak_hour: null, daily: {} },
  nsvt: 0, couplets: 1, triplets: 0, baseline_wide: false,
  patch_qrs_mv: 1.2, small_signal: false, nsvt_runs: [], long_vt_runs: [],
  bigeminy_episodes: 0, trigeminy_episodes: 0,
  ectopy_examples: [{ kind: 'PVC', first_beat: 8.8, last_beat: 8.8, start: 6.8, end: 16.8 }],
  analysis_hours: { rate: { monitored: 0.07 }, beats: { analysed: 0.05 } },
  recording_requests: [[8.8, 6.8, 16.8, 'example:PVC', null]],
  fast_narrow: { alerts: [], wct_wide_baseline: [], entries: [], held: 0 },
  vfvt_held: [], gap_search_withheld: [],
  beat_check: { waiting: 0 },
  rate_vote: { rule: null, held: { absence: 0, brady: 0 }, unsure: { absence: 0, brady: 0 } },
  alerts: [[40.0, 'pause', 'warning']]
};

function request(over = {}) {
  return {
    sessionId: SESSION,
    kind: 'periodic',
    atSec: 300,
    startedAtMs: STARTED,
    modelVersion: 'munji-ai-4da96f1',
    json: JSON.stringify(REPORT),
    ...over
  };
}

function freshDb() {
  const db = new FakeFirestore();
  db.data.set(`users/${P}`, { role: 'patient' });
  db.data.set(`users/${P2}`, { role: 'patient' });
  db.data.set(`users/${C}`, { role: 'caregiver' });
  return db;
}

const logger = { info: () => {}, warn: () => {} };
const call = (db, auth, data) =>
  handleAiReportSave({ auth, data }, { db, logger, Timestamp, FieldValue, now: () => NOW });

async function codeOf(p) {
  try {
    await p;
  } catch (e) {
    return e instanceof HttpsError ? e.code : `not HttpsError: ${e.message}`;
  }
  return 'no error';
}

const docPath = (uid = P, s = SESSION) => `users/${uid}/aiReports/${s}`;

test('A1 create, replace, same atSec, lower atSec', async () => {
  // Expected (before the first run): the first save creates the document;
  // a save with a higher atSec replaces it; the same atSec and kind again
  // changes nothing; a lower atSec changes nothing. Each answer is the
  // stored {kind, atSec}: {periodic, 300}, {periodic, 600}, {periodic, 600},
  // {periodic, 600}.
  // Result: as expected, first run (25 Dec 2026).
  const db = freshDb();
  const auth = { uid: P };

  expect(await call(db, auth, request())).toEqual({ kind: 'periodic', atSec: 300 });
  expect(db.writes).toEqual([{ op: 'create', path: docPath() }]);

  const later = request({ atSec: 600, json: JSON.stringify({ ...REPORT, rhythm_windows: 40 }) });
  expect(await call(db, auth, later)).toEqual({ kind: 'periodic', atSec: 600 });
  expect(db.writes).toHaveLength(2);
  expect(db.writes[1]).toEqual({ op: 'set', path: docPath() });
  expect(db.data.get(docPath()).json).toBe(later.json);

  expect(await call(db, auth, request({ atSec: 600 }))).toEqual({ kind: 'periodic', atSec: 600 });
  expect(await call(db, auth, request({ atSec: 299 }))).toEqual({ kind: 'periodic', atSec: 600 });
  expect(db.writes).toHaveLength(2);
  expect(db.data.get(docPath()).json).toBe(later.json);
});

test('A2 after a final, nothing changes', async () => {
  // Expected (before the first run): a final at 900 is stored; then a
  // periodic at 1200 changes nothing, its answer {final, 900}. The same for
  // an error report: after it, a snapshot at a higher atSec is answered
  // {error, ...} and nothing is written.
  // Result: as expected, first run (25 Dec 2026).
  const db = freshDb();
  const auth = { uid: P };
  expect(await call(db, auth, request({ kind: 'final', atSec: 900 })))
    .toEqual({ kind: 'final', atSec: 900 });
  expect(await call(db, auth, request({ kind: 'periodic', atSec: 1200 })))
    .toEqual({ kind: 'final', atSec: 900 });
  expect(db.writes).toHaveLength(1);
  expect(db.data.get(docPath()).kind).toBe('final');

  const other = 'fedcba9876543210fedcba9876543210';
  expect(await call(db, auth, request({ sessionId: other, kind: 'error', atSec: 50 })))
    .toEqual({ kind: 'error', atSec: 50 });
  expect(await call(db, auth, request({ sessionId: other, kind: 'snapshot', atSec: 60 })))
    .toEqual({ kind: 'error', atSec: 50 });
  expect(db.writes).toHaveLength(2);
});

test('A3 who: signed in, a patient, always the caller', async () => {
  // Expected (before the first run): not signed in: unauthenticated; a
  // caregiver: permission-denied; a request naming another patient (a
  // patientId, uid or path field) is saved under the caller's own uid and
  // never the named one. Nothing written for the first two.
  // Result: as expected, first run (25 Dec 2026).
  const db = freshDb();
  expect(await codeOf(call(db, null, request()))).toBe('unauthenticated');
  expect(await codeOf(call(db, {}, request()))).toBe('unauthenticated');
  expect(await codeOf(call(db, { uid: C }, request()))).toBe('permission-denied');
  expect(await codeOf(call(db, { uid: 'nobody' }, request()))).toBe('permission-denied');
  expect(db.writes).toEqual([]);

  await call(db, { uid: P }, request({ patientId: P2, uid: P2, path: docPath(P2) }));
  expect(db.data.has(docPath(P))).toBe(true);
  expect(db.data.has(docPath(P2))).toBe(false);
  expect(db.writes).toEqual([{ op: 'create', path: docPath(P) }]);
});

test('A4 each bad field: invalid-argument, nothing written', async () => {
  // Expected (before the first run): each of these is invalid-argument and
  // writes nothing: sessionId upper case, 31 hex, a number, missing; kind
  // 'daily', missing; atSec -1, a string, NaN; startedAtMs 5 min + 1 ms in
  // the future, 90 days + 1 ms old, a string; modelVersion with a space,
  // 65 characters, missing; json not parsing, an array, null, a number, a
  // string, missing the key alerts, alerts not an array, not a string, of
  // 900,001 bytes, and of 900,001 bytes counted in UTF-8 (2-byte
  // characters). A json of exactly 900,000 bytes is accepted.
  // Result: as expected, first run (25 Dec 2026).
  const db = freshDb();
  const auth = { uid: P };
  const { alerts, ...noAlerts } = REPORT;
  void alerts;
  const base = JSON.stringify(REPORT);
  // pad: a key whose value makes the whole text n bytes
  const empty = JSON.stringify({ ...REPORT, pad: '' });
  const sized = (n) =>
    JSON.stringify({ ...REPORT, pad: 'x'.repeat(n - Buffer.byteLength(empty, 'utf8')) });
  // 'é' is 2 bytes in UTF-8: fewer than 900,000 characters, more bytes
  const wide = JSON.stringify({
    ...REPORT,
    pad: 'é'.repeat(Math.ceil((900001 - Buffer.byteLength(empty, 'utf8')) / 2))
  });
  expect(Buffer.byteLength(sized(900001), 'utf8')).toBe(900001);
  expect(wide.length).toBeLessThan(900000);
  expect(Buffer.byteLength(wide, 'utf8')).toBeGreaterThan(900000);

  const bad = [
    { sessionId: SESSION.toUpperCase() },
    { sessionId: SESSION.slice(1) },
    { sessionId: 123 },
    { sessionId: undefined },
    { kind: 'daily' },
    { kind: undefined },
    { atSec: -1 },
    { atSec: '300' },
    { atSec: NaN },
    { startedAtMs: NOW + 5 * 60 * 1000 + 1 },
    { startedAtMs: NOW - 90 * 24 * 60 * 60 * 1000 - 1 },
    { startedAtMs: String(STARTED) },
    { modelVersion: 'munji ai' },
    { modelVersion: 'm'.repeat(65) },
    { modelVersion: undefined },
    { json: '{"rhythm_windows": 1' },
    { json: '[1, 2]' },
    { json: 'null' },
    { json: '7' },
    { json: '"text"' },
    { json: JSON.stringify(noAlerts) },
    { json: JSON.stringify({ ...REPORT, alerts: {} }) },
    { json: REPORT },
    { json: sized(900001) },
    { json: wide }
  ];
  for (const over of bad) {
    const data = request(over);
    for (const k of Object.keys(over)) if (over[k] === undefined) delete data[k];
    expect([over, await codeOf(call(db, auth, data))]).toEqual([over, 'invalid-argument']);
  }
  expect(db.writes).toEqual([]);
  expect(db.data.has(docPath())).toBe(false);

  const exact = sized(MAX_JSON_BYTES);
  expect(Buffer.byteLength(exact, 'utf8')).toBe(900000);
  expect(await call(db, auth, request({ json: exact }))).toEqual({ kind: 'periodic', atSec: 300 });
  expect(base.length).toBeLessThan(2000);
});

test('A5 the stored fields', async () => {
  // Expected (before the first run): the document has exactly sessionId,
  // kind, atSec, startedAt (a Timestamp of startedAtMs), modelVersion,
  // schemaVersion 1, json (the text as sent), sizeBytes (its UTF-8 bytes),
  // createdAt and updatedAt (server time), expireAt = startedAt +
  // DAILY_RETENTION_MS, the one constant of summaries.js, 730 days. A
  // replace keeps the first createdAt and sets updatedAt again.
  // Result: as expected, first run (25 Dec 2026).
  const db = freshDb();
  const json = JSON.stringify({ ...REPORT, note: 'é' });
  await saveAiReport(db, P, request({ json }), NOW, deps);
  const d = db.data.get(docPath());
  expect(Object.keys(d).sort()).toEqual([
    'atSec', 'createdAt', 'expireAt', 'json', 'kind', 'modelVersion',
    'schemaVersion', 'sessionId', 'sizeBytes', 'startedAt', 'updatedAt'
  ]);
  expect(d.sessionId).toBe(SESSION);
  expect(d.kind).toBe('periodic');
  expect(d.atSec).toBe(300);
  expect(d.startedAt).toBeInstanceOf(Timestamp);
  expect(d.startedAt.toMillis()).toBe(STARTED);
  expect(d.modelVersion).toBe('munji-ai-4da96f1');
  expect(d.schemaVersion).toBe(1);
  expect(d.json).toBe(json);
  expect(d.sizeBytes).toBe(Buffer.byteLength(json, 'utf8'));
  expect(d.sizeBytes).toBe(json.length + 1);
  expect(d.createdAt).toBe(SERVER_TIME);
  expect(d.updatedAt).toBe(SERVER_TIME);
  expect(DAILY_RETENTION_MS).toBe(730 * 24 * 60 * 60 * 1000);
  expect(d.expireAt.toMillis()).toBe(STARTED + DAILY_RETENTION_MS);

  const firstCreated = Timestamp.fromMillis(NOW - 1000);
  db.data.set(docPath(), { ...d, createdAt: firstCreated });
  await saveAiReport(db, P, request({ atSec: 600, kind: 'final', startedAtMs: STARTED + 2 }), NOW, deps);
  const r = db.data.get(docPath());
  expect(r.createdAt).toBe(firstCreated);
  expect(r.updatedAt).toBe(SERVER_TIME);
  expect(r.kind).toBe('final');
  expect(r.startedAt.toMillis()).toBe(STARTED + 2);
  expect(r.expireAt.toMillis()).toBe(STARTED + 2 + DAILY_RETENTION_MS);
});
