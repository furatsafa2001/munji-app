/**
 * The alert document, users/{patientId}/events/{eventId}, and the four
 * callables that change it (alert contract of 23 December 2026).
 *
 *   alert_raise            the patient's phone: the AI's alert or the SOS
 *   alert_patient_answer   the patient: 'ok' or 'symptoms', while asked
 *   alert_ack              a linked caregiver: "I've got it", first one wins
 *   alert_ambulance        a linked caregiver: 'yes' or 'no', first one wins
 *
 * The apps only read the document; the rules forbid any client write. Each
 * function answers with the alert as it is after the call,
 * {status, closeReason, ack, ambulance}, the times in ack and ambulance in
 * milliseconds (AlertReply.parse in the app).
 *
 * The tier comes from alertKinds.json, never from the phone. An emergent or
 * tech alert always goes out now; only an urgent one may ask the patient
 * first. A wrong or missing modelVersion is stored as null and the alert is
 * kept: losing an alert is worse than a missing version.
 *
 * As in links.js, the core functions take `db` and `now` so the tests can
 * run them against the emulator with a fixed clock. The callables are in
 * alertCallables.js.
 */

const { HttpsError } = require('firebase-functions/v2/https');
const logger = require('firebase-functions/logger');

const KINDS = require('./alertKinds.json');
const { EVENT_ID, text } = require('./checks');
const { displayName } = require('./links');

// The phone stops sending after an hour; so does the server accept.
const MAX_AGE_MS = 60 * 60 * 1000;
const FLOWS = ['now', 'ask_patient_first'];
const CLOSED = ['patient_ok', 'closed', 'notified'];
const PATIENT_ID = /^[^/]{1,128}$/;

// Logs carry the alert's id, kind, status and error code only: never a
// heart rate, a name or an email.

/**
 * Filled in by the timers and the pushes (alertTasks.js). afterChange is
 * called once after every change of an alert, in all four functions, with
 * the document before (null for a new alert) and after; never when nothing
 * changed. onRepeat is called when alert_raise comes again for an alert the
 * server has, so that timers a failed first call could not add are added
 * then (each timer's fixed id keeps them from being added twice).
 */
const hooks = {
  afterChange: async (patientId, eventId, before, after) => {}, // eslint-disable-line no-unused-vars
  onRepeat: async (patientId, eventId, doc) => {} // eslint-disable-line no-unused-vars
};

// ── pure helpers (unit tested without the emulator) ──────────────────────

const has = (o, k) => Object.prototype.hasOwnProperty.call(o, k);
const isEventId = (v) => typeof v === 'string' && EVENT_ID.test(v);
const tierOf = (kind) => (typeof kind === 'string' && has(KINDS, kind) ? KINDS[kind] : null);
const ms = (t) => (t && typeof t.toMillis === 'function' ? t.toMillis() : null);

function cleanHr(v) {
  return typeof v === 'number' && Number.isFinite(v) && v >= 20 && v <= 300 ? v : null;
}

function isClosed(d) {
  return d.tier === 'tech' || CLOSED.includes(d.status);
}

// Names written as two words, kept whole: as firstNameOf in the app.
const JOINED = Object.freeze(['عبد', 'أبو', 'ابو', 'أم', 'ام']);

function firstName(user) {
  const parts = displayName(user).trim().split(/\s+/).filter(Boolean);
  if (!parts.length) return '';
  return parts.length > 1 && JOINED.includes(parts[0]) ? `${parts[0]} ${parts[1]}` : parts[0];
}

/**
 * alert_raise's request, checked. Throws invalid-argument for an id or kind
 * it cannot take. `notes` says what was corrected, for the logs.
 */
function parseRaise(data) {
  const d = data || {};
  if (!isEventId(d.eventId)) throw new HttpsError('invalid-argument', 'bad-event-id');
  const tier = tierOf(d.kind);
  if (!tier) throw new HttpsError('invalid-argument', 'bad-kind');
  if (!Number.isSafeInteger(d.detectedAt) || d.detectedAt <= 0) {
    throw new HttpsError('invalid-argument', 'bad-detected-at');
  }

  const sos = d.kind === 'sos';
  const asked = d.caregiver;
  const flow = tier === 'urgent' && asked === 'ask_patient_first' ? 'ask_patient_first' : 'now';
  const modelVersion = sos ? null : text(d.modelVersion);

  return {
    eventId: d.eventId,
    kind: d.kind,
    tier,
    flow,
    source: sos ? 'sos' : 'ai',
    detectedAt: d.detectedAt,
    modelVersion,
    hrAtEvent: cleanHr(d.hrAtEvent),
    notes: {
      tierDiffers: d.tier !== tier,
      flowChanged: asked !== flow,
      flowUnknown: !FLOWS.includes(asked),
      noModelVersion: !sos && modelVersion === null
    }
  };
}

/** The document of a new alert, from parseRaise's result. */
function newAlert(p, nowMs, Timestamp) {
  const now = Timestamp.fromMillis(nowMs);
  const doc = {
    kind: p.kind,
    tier: p.tier,
    flow: p.flow,
    source: p.source,
    detectedAt: Timestamp.fromMillis(p.detectedAt),
    createdAt: now,
    hrAtEvent: p.hrAtEvent,
    modelVersion: p.modelVersion,
    status: 'sent',
    patient: null,
    sentAt: null,
    closedAt: null,
    closeReason: null,
    ack: null,
    ambulance: null,
    stripId: null,
    sends: { count: 0, lastAt: null, sms: 0 }
  };
  if (p.tier === 'tech') {
    doc.status = 'notified';                 // closed from the start
    doc.closedAt = now;
  } else if (p.flow === 'ask_patient_first') {
    doc.status = 'asking_patient';
    doc.patient = { askedAt: now, answer: null, answeredAt: null };
  } else {
    doc.sentAt = now;
  }
  return doc;
}

/** What every function answers with. */
function reply(d) {
  const a = d.ack;
  const b = d.ambulance;
  return {
    status: d.status || '',
    closeReason: d.closeReason || null,
    ack: a ? { by: a.by, byName: a.byName || '', at: ms(a.at) } : null,
    ambulance: b ? { answer: b.answer, by: b.by, byName: b.byName || '', at: ms(b.at) } : null
  };
}

const handled = (now) => ({ status: 'closed', closeReason: 'handled', closedAt: now });

/** alert_ack's change, or null when there is none to make. */
function ackChange(d, who, now) {
  if (isClosed(d) || d.ack || !['sent', 'asking_patient'].includes(d.status)) return null;
  const u = { ack: who, status: 'acknowledged' };
  if (d.ambulance && d.ambulance.answer === 'yes') Object.assign(u, handled(now));
  return u;
}

/** alert_ambulance's change, or null when there is none to make. */
function ambulanceChange(d, who, now, answer) {
  if (isClosed(d) || d.ambulance) return null;
  const u = { ambulance: { answer, ...who } };
  if (d.status === 'acknowledged' && answer === 'yes') Object.assign(u, handled(now));
  return u;
}

/** alert_patient_answer's change, or null when there is none to make. */
function answerChange(d, answer, now) {
  if (d.status !== 'asking_patient') return null;
  const patient = { ...(d.patient || {}), answer, answeredAt: now };
  return answer === 'ok'
    ? { status: 'patient_ok', closeReason: 'patient_ok', closedAt: now, patient }
    : { status: 'sent', sentAt: now, patient };
}

// ── core (runs against Firestore) ────────────────────────────────────────

const alertRef = (db, patientId, eventId) => db.doc(`users/${patientId}/events/${eventId}`);

async function run(db, fn) {
  const out = await db.runTransaction(fn);
  if (out.error) throw new HttpsError(out.error[0], out.error[1]);
  return out;
}

/**
 * A strip that came before its alert: the oldest recording with the
 * alert's eventId. Written only if the alert has no strip yet (the trigger,
 * linkStripToAlert, may have written one meanwhile). Ordered here, not in
 * the query, so no composite index is needed.
 */
async function linkEarlierStrip(db, patientId, eventId) {
  const snap = await db.collection(`users/${patientId}/recordings`)
    .where('eventId', '==', eventId)
    .get();
  if (snap.empty) return null;
  const key = (d) => ms(d.get('createdAt')) ?? Number.MAX_SAFE_INTEGER;
  const oldest = snap.docs.slice().sort((a, b) => key(a) - key(b) || (a.id < b.id ? -1 : 1))[0];

  const ref = alertRef(db, patientId, eventId);
  return db.runTransaction(async (tx) => {
    const alert = await tx.get(ref);
    if (!alert.exists) return null;
    const current = alert.get('stripId');
    if (current) return current;
    tx.update(ref, { stripId: oldest.id });
    return oldest.id;
  });
}

async function raiseAlert(db, uid, data, nowMs, { Timestamp }) {
  const user = (await db.doc(`users/${uid}`).get()).data();
  if (!user || user.role !== 'patient' || user.disabled) {
    throw new HttpsError('permission-denied', 'not-patient');
  }
  const p = parseRaise(data);
  const ids = { eventId: p.eventId, kind: p.kind };
  if (p.notes.tierDiffers) logger.info('alert tier differs', ids);
  if (p.notes.flowUnknown || p.notes.flowChanged) logger.info('alert flow set', { ...ids, flow: p.flow });
  if (p.notes.noModelVersion) logger.info('alert without model version', ids);

  const ref = alertRef(db, uid, p.eventId);
  const out = await run(db, async (tx) => {
    const snap = await tx.get(ref);
    if (snap.exists) return { doc: snap.data(), created: false };
    // The age is checked on creation only: a repeat of an alert the server
    // already has answers with its state, however old it is by now.
    if (nowMs - p.detectedAt > MAX_AGE_MS) return { error: ['failed-precondition', 'too-old'] };
    const doc = newAlert(p, nowMs, Timestamp);
    tx.create(ref, doc);
    return { doc, created: true };
  });

  let doc = out.doc;
  if (!doc.stripId) {
    const stripId = await linkEarlierStrip(db, uid, p.eventId);
    if (stripId) doc = { ...doc, stripId };
  }
  logger.info(out.created ? 'alert raised' : 'alert raise repeated', { ...ids, status: doc.status });
  if (out.created) await hooks.afterChange(uid, p.eventId, null, doc);
  else await hooks.onRepeat(uid, p.eventId, doc);
  return reply(doc);
}

async function patientAnswer(db, uid, data, nowMs, { Timestamp }) {
  const eventId = data && data.eventId;
  const answer = data && data.answer;
  if (!isEventId(eventId)) throw new HttpsError('invalid-argument', 'bad-event-id');
  if (answer !== 'ok' && answer !== 'symptoms') throw new HttpsError('invalid-argument', 'bad-answer');

  const ref = alertRef(db, uid, eventId);
  const out = await run(db, async (tx) => {
    const snap = await tx.get(ref);
    if (!snap.exists) return { error: ['not-found', 'no-alert'] };
    const before = snap.data();
    const u = answerChange(before, answer, Timestamp.fromMillis(nowMs));
    if (!u) return { before, after: before, changed: false };
    tx.update(ref, u);
    return { before, after: { ...before, ...u }, changed: true };
  });
  return finish(uid, eventId, out, 'alert answered');
}

/**
 * alert_ack and alert_ambulance: the caller must be in the patient's
 * caregiverIds, the list every rule reads (links.js). Checked before the
 * alert, so an unlinked caller cannot learn whether it exists.
 */
async function caregiverCall(db, uid, data, nowMs, Timestamp, change, what) {
  const patientId = data && data.patientId;
  const eventId = data && data.eventId;
  if (typeof patientId !== 'string' || !PATIENT_ID.test(patientId)) {
    throw new HttpsError('invalid-argument', 'bad-patient-id');
  }
  if (!isEventId(eventId)) throw new HttpsError('invalid-argument', 'bad-event-id');

  const ref = alertRef(db, patientId, eventId);
  const out = await run(db, async (tx) => {
    const [patientSnap, callerSnap, snap] = await Promise.all([
      tx.get(db.doc(`users/${patientId}`)),
      tx.get(db.doc(`users/${uid}`)),
      tx.get(ref)
    ]);
    const patient = patientSnap.data();
    const linked = (patient && patient.patient && patient.patient.caregiverIds) || [];
    if (!linked.includes(uid)) return { error: ['permission-denied', 'not-linked'] };
    if (!snap.exists) return { error: ['not-found', 'no-alert'] };

    const before = snap.data();
    const now = Timestamp.fromMillis(nowMs);
    const who = { by: uid, byName: firstName(callerSnap.data()), at: now };
    const u = change(before, who, now);
    if (!u) return { before, after: before, changed: false };
    tx.update(ref, u);
    return { before, after: { ...before, ...u }, changed: true };
  });
  return finish(patientId, eventId, out, what);
}

async function ackAlert(db, uid, data, nowMs, { Timestamp }) {
  return caregiverCall(db, uid, data, nowMs, Timestamp, ackChange, 'alert ack');
}

async function ambulanceAnswer(db, uid, data, nowMs, { Timestamp }) {
  const answer = data && data.answer;
  if (answer !== 'yes' && answer !== 'no') throw new HttpsError('invalid-argument', 'bad-answer');
  return caregiverCall(db, uid, data, nowMs, Timestamp,
    (d, who, now) => ambulanceChange(d, who, now, answer), 'alert ambulance');
}

async function finish(patientId, eventId, out, what) {
  logger.info(what, { eventId, kind: out.after.kind, status: out.after.status, changed: out.changed });
  if (out.changed) await hooks.afterChange(patientId, eventId, out.before, out.after);
  return reply(out.after);
}

module.exports = {
  KINDS,
  MAX_AGE_MS,
  hooks,
  isClosed,
  firstName,
  parseRaise,
  newAlert,
  reply,
  ackChange,
  ambulanceChange,
  answerChange,
  raiseAlert,
  patientAnswer,
  ackAlert,
  ambulanceAnswer
};
