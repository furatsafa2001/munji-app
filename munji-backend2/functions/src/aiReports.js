/**
 * The AI's report of one wear (task R3): users/{patientId}/aiReports/{sessionId}.
 *
 * The phone's AI writes a cumulative report of each wear (AiReportOut):
 * 'periodic' every 300 s of signal, 'snapshot' when the app goes to the
 * background, 'final' at the wear's end, 'error' when its session fails.
 * The latest holds everything before it, so the server keeps one document
 * per wear: the latest report the phone sent. A 'final' or 'error' report is
 * the record: after it, nothing in that document changes.
 *
 * Only this callable writes it, after checking it. The report is stored as
 * the phone's JSON text (field `json`): Firestore cannot keep its arrays of
 * arrays. It is kept as long as the daily summaries (DAILY_RETENTION_MS).
 *
 * The AI's counts are not exact enough to stand alone: the doctor reads them
 * with the ECG of each kind (the example strips, recordings of kind
 * 'example'). How the doctor's report shows them is not decided here.
 *
 * Logs carry ids and fixed reason codes only, never a number of the report.
 */

const { onCall, HttpsError } = require('firebase-functions/v2/https');
const logger = require('firebase-functions/logger');

const { db, Timestamp, FieldValue } = require('./admin');

const { RETENTION_DAYS, MAX_FUTURE_MS } = require('./ecgFormat');
const { DAILY_RETENTION_MS } = require('./summaries');
const { DAY_MS } = require('./riyadh');
const { text } = require('./recordings');

const SCHEMA_VERSION = 1;
// Under Firestore's 1 MiB document limit, with room for the other fields.
const MAX_JSON_BYTES = 900000;
const SESSION_ID = /^[0-9a-f]{32}$/;
const KINDS = Object.freeze(['periodic', 'snapshot', 'final', 'error']);
// A wear's start may be as old as an alert strip may be.
const MAX_AGE_MS = RETENTION_DAYS * DAY_MS;

// Keys DecisionLayer.report() always has (decision_layer.dart), with the
// type each must be. Four are checked, not all 31.
const REQUIRED_KEYS = Object.freeze({
  rhythm_windows: 'number',
  beats: 'object',
  alerts: 'array',
  analysis_hours: 'object'
});

const isFinal = (kind) => kind === 'final' || kind === 'error';

function typeOf(v) {
  if (Array.isArray(v)) return 'array';
  if (v === null) return 'null';
  return typeof v;
}

/** Throws invalid-argument with a fixed reason code. */
function refuse(reason) {
  throw new HttpsError('invalid-argument', reason);
}

/**
 * The request, checked. Returns the fields to store, or throws
 * invalid-argument. Nothing here reads the database.
 */
function checkRequest(data, nowMs) {
  const d = data && typeof data === 'object' ? data : {};
  if (typeof d.sessionId !== 'string' || !SESSION_ID.test(d.sessionId)) refuse('bad-session-id');
  if (!KINDS.includes(d.kind)) refuse('bad-kind');
  if (typeof d.atSec !== 'number' || !Number.isFinite(d.atSec) || d.atSec < 0) refuse('bad-at');
  const s = d.startedAtMs;
  if (typeof s !== 'number' || !Number.isFinite(s) ||
      s > nowMs + MAX_FUTURE_MS || s < nowMs - MAX_AGE_MS) {
    refuse('bad-started-at');
  }
  const modelVersion = text(d.modelVersion);
  if (modelVersion === null) refuse('bad-model-version');

  if (typeof d.json !== 'string') refuse('bad-json');
  const sizeBytes = Buffer.byteLength(d.json, 'utf8');
  if (sizeBytes > MAX_JSON_BYTES) refuse('too-large');
  let report;
  try {
    report = JSON.parse(d.json);
  } catch (_) {
    refuse('bad-json');
  }
  if (typeOf(report) !== 'object') refuse('not-an-object');
  for (const [key, type] of Object.entries(REQUIRED_KEYS)) {
    if (!Object.prototype.hasOwnProperty.call(report, key) || typeOf(report[key]) !== type) {
      refuse('missing-key');
    }
  }

  return {
    sessionId: d.sessionId,
    kind: d.kind,
    atSec: d.atSec,
    startedAtMs: Math.round(s),
    modelVersion,
    json: d.json,
    sizeBytes
  };
}

/**
 * The caller, checked: signed in, email not unverified (as linkCallables.js),
 * a patient. The patient is always the caller, never the request.
 */
async function callerPatient(db, auth) {
  const uid = auth && auth.uid;
  if (!uid) throw new HttpsError('unauthenticated', 'sign-in');
  if (auth.token && auth.token.email_verified === false) {
    throw new HttpsError('failed-precondition', 'verify-email');
  }
  const user = await db.doc(`users/${uid}`).get();
  if (!user.exists || user.get('role') !== 'patient') {
    throw new HttpsError('permission-denied', 'patient-only');
  }
  return uid;
}

/**
 * Saves the report of one wear for the patient `uid`, in a transaction.
 * Returns { answer: { kind, atSec } of the stored document, outcome }.
 *
 *   none yet                         -> created
 *   stored is final or error         -> unchanged
 *   lower atSec than the stored one  -> unchanged
 *   same atSec and kind              -> unchanged
 *   else                             -> replaced
 */
async function saveAiReport(db, uid, data, nowMs, { Timestamp, FieldValue }) {
  const r = checkRequest(data, nowMs);
  const ref = db.doc(`users/${uid}/aiReports/${r.sessionId}`);

  return db.runTransaction(async (tx) => {
    const snap = await tx.get(ref);
    if (snap.exists) {
      const kind = snap.get('kind');
      const atSec = snap.get('atSec');
      if (isFinal(kind) || r.atSec < atSec || (r.atSec === atSec && r.kind === kind)) {
        return { answer: { kind, atSec }, outcome: 'unchanged' };
      }
    }
    const doc = {
      sessionId: r.sessionId,
      kind: r.kind,
      atSec: r.atSec,
      startedAt: Timestamp.fromMillis(r.startedAtMs),
      modelVersion: r.modelVersion,
      schemaVersion: SCHEMA_VERSION,
      json: r.json,
      sizeBytes: r.sizeBytes,
      updatedAt: FieldValue.serverTimestamp(),
      expireAt: Timestamp.fromMillis(r.startedAtMs + DAILY_RETENTION_MS)
    };
    if (snap.exists) {
      doc.createdAt = snap.get('createdAt');
      tx.set(ref, doc);
      return { answer: { kind: r.kind, atSec: r.atSec }, outcome: 'replaced' };
    }
    doc.createdAt = FieldValue.serverTimestamp();
    tx.create(ref, doc);
    return { answer: { kind: r.kind, atSec: r.atSec }, outcome: 'created' };
  });
}

/** The callable's body: `deps` is { db, logger, Timestamp, FieldValue, now }. */
async function handleAiReportSave(request, deps) {
  const { db, logger } = deps;
  const uid = await callerPatient(db, request.auth);
  const sessionId = request.data && typeof request.data.sessionId === 'string' &&
    SESSION_ID.test(request.data.sessionId) ? request.data.sessionId : null;
  try {
    const { answer, outcome } = await saveAiReport(db, uid, request.data, deps.now(), deps);
    logger.info('ai report', { patientId: uid, sessionId, outcome });
    return answer;
  } catch (e) {
    if (e instanceof HttpsError && e.code === 'invalid-argument') {
      logger.warn('ai report rejected', { patientId: uid, sessionId, reason: e.message });
    }
    throw e;
  }
}

// me-central1, from admin.js's global options.
const aiReportSave = onCall((request) =>
  handleAiReportSave(request, { db, logger, Timestamp, FieldValue, now: Date.now }));

module.exports = {
  aiReportSave,
  saveAiReport,
  checkRequest,
  callerPatient,
  handleAiReportSave,
  MAX_JSON_BYTES,
  SCHEMA_VERSION,
  REQUIRED_KEYS,
  KINDS
};
