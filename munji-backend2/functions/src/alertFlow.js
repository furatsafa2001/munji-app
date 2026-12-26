/**
 * What happens after an alert changes: the timers (Cloud Tasks) and the
 * pushes. Task 10, parts 2 and 3.
 *
 *   alertPatientTimeout   30 s after askedAt: still asking → sent
 *   alertAmbulanceCheck    1 min after sentAt: "did you call the ambulance?"
 *   alertAmbulanceRemind   2 min after sentAt: no answer or 'no' → the 997
 *                          reminder, once
 *   alertResend            every 5 min after sentAt, at most 12 times,
 *                          while nobody has taken it
 *   alertClose             1 h after sentAt: still open → closed, timeout
 *
 * The timers are added when an alert first goes out to the caregivers,
 * or when the patient is first asked. A tech alert, or one that is closed,
 * gets none. Each task has a fixed id, a hash of the patient, the alert
 * and the timer (and the resend's number), so Cloud Tasks refuses a second
 * copy. Each handler reads the alert in a transaction and acts only if its
 * state still calls for it, so a task that runs twice, or after the state
 * moved on, changes nothing.
 *
 * Everything takes `ctx` = {db, Timestamp, queue, notify}: the tests give a
 * fake queue and a fake notify, and a fixed clock (`nowMs`).
 *
 * The task functions are named in camelCase, not like the callables
 * (alert_raise): firebase-tools makes each one's Cloud Tasks queue with the
 * function's name, and a queue name may not hold an underscore.
 */

const crypto = require('crypto');
const logger = require('firebase-functions/logger');

const { EVENT_ID } = require('./checks');
const { isClosed } = require('./alerts');

const SECOND = 1000;
const MINUTE = 60 * SECOND;

const PATIENT_TIMEOUT_MS = 30 * SECOND;
const AMBULANCE_CHECK_MS = 1 * MINUTE;
const AMBULANCE_REMIND_MS = 2 * MINUTE;
const RESEND_EVERY_MS = 5 * MINUTE;
const RESENDS = 12;
// The 12th resend is at the hour itself. The close comes 10 s later, so the
// 12th always goes out before the alert closes.
const CLOSE_AFTER_MS = 60 * MINUTE + 10 * SECOND;

const TIMERS = Object.freeze({
  patientTimeout: 'alertPatientTimeout',
  ambulanceCheck: 'alertAmbulanceCheck',
  ambulanceRemind: 'alertAmbulanceRemind',
  resend: 'alertResend',
  close: 'alertClose'
});

const PATIENT_ID = /^[^/]{1,128}$/;
const ms = (t) => (t && typeof t.toMillis === 'function' ? t.toMillis() : null);

/** Hashed, as Cloud Tasks advises for ids that de-duplicate. */
function taskId(patientId, eventId, timer, n) {
  const key = `${patientId}/${eventId}/${timer}${n ? `/${n}` : ''}`;
  return crypto.createHash('sha256').update(key).digest('hex');
}

// ── what to add (pure) ───────────────────────────────────────────────────

/** When the alert went out to the caregivers: sentAt, or the ack if it was
 * taken while the patient was still being asked (then it has no sentAt). */
function outAt(d) {
  return ms(d.sentAt) ?? (d.ack ? ms(d.ack.at) : null);
}

/** The timers of an alert that is out to the caregivers. */
function outTimers(patientId, eventId, d) {
  const base = outAt(d);
  if (base === null) return [];
  const t = (timer, at, n) => ({
    timer, scheduleMs: at, id: taskId(patientId, eventId, timer, n),
    data: n ? { patientId, eventId, n } : { patientId, eventId }
  });
  const list = [
    t(TIMERS.ambulanceCheck, base + AMBULANCE_CHECK_MS),
    t(TIMERS.ambulanceRemind, base + AMBULANCE_REMIND_MS),
    t(TIMERS.close, base + CLOSE_AFTER_MS)
  ];
  if (!d.ack) {
    for (let n = 1; n <= RESENDS; n++) list.push(t(TIMERS.resend, base + n * RESEND_EVERY_MS, n));
  }
  return list;
}

function askTimer(patientId, eventId, d) {
  const asked = ms(d.patient && d.patient.askedAt);
  if (asked === null) return [];
  return [{
    timer: TIMERS.patientTimeout, scheduleMs: asked + PATIENT_TIMEOUT_MS,
    id: taskId(patientId, eventId, TIMERS.patientTimeout), data: { patientId, eventId }
  }];
}

const isOut = (d) => !isClosed(d) && d.status !== 'asking_patient';

/**
 * What one change calls for: the timers to add and the pushes to send.
 * `before` is null for a new alert.
 */
function planChange(patientId, eventId, before, after) {
  const timers = [];
  const pushes = [];
  if (after.tier === 'tech') {
    if (!before) pushes.push('tech');
    return { timers, pushes };
  }
  if (after.status === 'asking_patient' && (!before || before.status !== 'asking_patient')) {
    timers.push(...askTimer(patientId, eventId, after));
  }
  // Out to the caregivers for the first time: created out, or out of asking.
  if (isOut(after) && (!before || before.status === 'asking_patient')) {
    timers.push(...outTimers(patientId, eventId, after));
    // Taken while still asking (the patient timer did not run): the one who
    // took it has seen it; no alert push.
    if (after.status === 'sent') pushes.push('alert');
  }
  if (after.status === 'patient_ok' && before && before.status !== 'patient_ok') pushes.push('patient_ok');
  return { timers, pushes };
}

/** The timers an alert's state calls for, whatever came before: for a
 * repeated alert_raise, in case the first one stopped before its timers
 * were added. Duplicates are refused by their ids. */
function planState(patientId, eventId, d) {
  if (d.tier === 'tech' || isClosed(d)) return [];
  if (d.status === 'asking_patient') return askTimer(patientId, eventId, d);
  return outTimers(patientId, eventId, d);
}

// ── adding ───────────────────────────────────────────────────────────────

async function addTimers(ctx, list) {
  let added = 0;
  for (const t of list) {
    if (await ctx.queue.enqueue(t.timer, t.data, { scheduleMs: t.scheduleMs, id: t.id })) added += 1;
  }
  return added;
}

/** alerts.hooks.afterChange: the pushes first (an alert must not wait on
 * Cloud Tasks), then the timers. A failed enqueue throws, so the phone
 * sends alert_raise again and onRepeat adds what is missing. */
async function onChange(ctx, patientId, eventId, before, after) {
  const plan = planChange(patientId, eventId, before, after);
  for (const p of plan.pushes) await ctx.notify(p, patientId, eventId);
  const added = await addTimers(ctx, plan.timers);
  if (plan.timers.length) {
    logger.info('alert timers', { eventId, kind: after.kind, status: after.status, added });
  }
}

/** alerts.hooks.onRepeat: alert_raise for an alert the server has. */
async function onRepeat(ctx, patientId, eventId, doc) {
  const added = await addTimers(ctx, planState(patientId, eventId, doc));
  if (added) logger.info('alert timers restored', { eventId, kind: doc.kind, status: doc.status, added });
}

// ── the handlers ─────────────────────────────────────────────────────────

function taskData(data, needsN) {
  const d = data || {};
  if (typeof d.patientId !== 'string' || !PATIENT_ID.test(d.patientId)) return null;
  if (typeof d.eventId !== 'string' || !EVENT_ID.test(d.eventId)) return null;
  if (needsN && !(Number.isInteger(d.n) && d.n >= 1 && d.n <= RESENDS)) return null;
  return d;
}

/**
 * Runs `decide(alert)` in a transaction. `decide` returns null (nothing to
 * do) or {update, push}: the fields to write (may be empty) and the push
 * to send once the transaction has committed.
 */
async function step(ctx, name, data, nowMs, decide, needsN = false) {
  const d = taskData(data, needsN);
  if (!d) {
    logger.warn('alert timer refused', { timer: name, code: 'bad-data' });
    return { done: false };
  }
  const ref = ctx.db.doc(`users/${d.patientId}/events/${d.eventId}`);
  const out = await ctx.db.runTransaction(async (tx) => {
    const snap = await tx.get(ref);
    if (!snap.exists) return null;
    const before = snap.data();
    const r = decide(before, ctx.Timestamp.fromMillis(nowMs), d);
    if (!r) return { before, after: before, done: false };
    if (r.update && Object.keys(r.update).length) tx.update(ref, r.update);
    return { before, after: { ...before, ...(r.update || {}) }, done: true, push: r.push };
  });
  if (!out) {
    logger.info('alert timer', { timer: name, eventId: d.eventId, code: 'no-alert' });
    return { done: false };
  }
  logger.info('alert timer', {
    timer: name, eventId: d.eventId, kind: out.after.kind, status: out.after.status, done: out.done
  });
  if (out.done && out.push) await ctx.notify(out.push, d.patientId, d.eventId);
  return { ...out, patientId: d.patientId, eventId: d.eventId };
}

/** 30 s and the patient has not answered: out to the caregivers. */
async function patientTimeout(ctx, data, nowMs) {
  const out = await step(ctx, TIMERS.patientTimeout, data, nowMs, (a, now) =>
    a.status === 'asking_patient' ? { update: { status: 'sent', sentAt: now } } : null);
  // The same as an answer of 'symptoms': its timers and its push.
  if (out.done) await onChange(ctx, out.patientId, out.eventId, out.before, out.after);
  return out;
}

/** A minute out: ask the caregivers about the ambulance, once. */
async function ambulanceCheck(ctx, data, nowMs) {
  return step(ctx, TIMERS.ambulanceCheck, data, nowMs, (a, now) =>
    !isClosed(a) && !a.ambulance && !a.ambulanceAskedAt
      ? { update: { ambulanceAskedAt: now }, push: 'ambulance_ask' }
      : null);
}

/** Two minutes out, nobody said 'yes': the 997 reminder, once. */
async function ambulanceRemind(ctx, data, nowMs) {
  return step(ctx, TIMERS.ambulanceRemind, data, nowMs, (a, now) =>
    !isClosed(a) && !a.reminderAt && (!a.ambulance || a.ambulance.answer === 'no')
      ? { update: { reminderAt: now }, push: 'ambulance_remind' }
      : null);
}

/** Every 5 minutes while nobody took it. sends.count is how many resends
 * went out, so the nth runs only once, and never past the 12th. */
async function resend(ctx, data, nowMs) {
  return step(ctx, TIMERS.resend, data, nowMs, (a, now, d) => {
    const count = (a.sends && a.sends.count) || 0;
    if (a.ack || isClosed(a) || a.status !== 'sent' || count >= d.n || count >= RESENDS) return null;
    return {
      update: { sends: { ...(a.sends || {}), count: count + 1, lastAt: now } },
      push: 'resend'
    };
  }, true);
}

/** An hour out and still open: closed by timeout. */
async function close(ctx, data, nowMs) {
  return step(ctx, TIMERS.close, data, nowMs, (a, now) =>
    isClosed(a) ? null : { update: { status: 'closed', closeReason: 'timeout', closedAt: now } });
}

module.exports = {
  TIMERS,
  RESENDS,
  PATIENT_TIMEOUT_MS,
  AMBULANCE_CHECK_MS,
  AMBULANCE_REMIND_MS,
  RESEND_EVERY_MS,
  CLOSE_AFTER_MS,
  taskId,
  planChange,
  planState,
  onChange,
  onRepeat,
  patientTimeout,
  ambulanceCheck,
  ambulanceRemind,
  resend,
  close
};
