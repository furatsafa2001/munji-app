/**
 * The alert timers (task 10, part 2) against the Firestore emulator, with
 * a fake task queue, a fake notify and a fixed clock. The handlers are
 * called directly, at the time each task was due.
 *
 *   cd munji-backend2
 *   npm run test:alerts
 *
 * Above each test: what it should do, written before the first run. Below
 * the expectation: what the run gave.
 */
process.env.GCLOUD_PROJECT = process.env.GCLOUD_PROJECT || 'munji-dev';
if (!process.env.FIRESTORE_EMULATOR_HOST) {
  throw new Error('Run through `npm run test:alerts` so the emulator is up.');
}
// Transactions on the emulator can take seconds on a cold start.
jest.setTimeout(20000);

const { db, admin, Timestamp } = require('../src/admin');
const alerts = require('../src/alerts');
const flow = require('../src/alertFlow');

const P = 'p_patient';
const C1 = 'c_first';
const ID = '0123456789abcdef0123456789abcdef';
const T0 = Date.UTC(2026, 11, 26, 9, 0, 0);
const SEC = 1000;
const MIN = 60 * SEC;

const HANDLERS = {
  [flow.TIMERS.patientTimeout]: flow.patientTimeout,
  [flow.TIMERS.ambulanceCheck]: flow.ambulanceCheck,
  [flow.TIMERS.ambulanceRemind]: flow.ambulanceRemind,
  [flow.TIMERS.resend]: flow.resend,
  [flow.TIMERS.close]: flow.close
};

/** As Cloud Tasks: a task with an id it has seen is refused. */
function fakeQueue() {
  const tasks = new Map();
  return {
    tasks,
    enqueues: 0,
    fail: false,
    async enqueue(timer, data, { scheduleMs, id }) {
      this.enqueues += 1;
      if (this.fail) throw Object.assign(new Error('unavailable'), { code: 'functions/unavailable' });
      if (tasks.has(id)) return false;
      tasks.set(id, { timer, data, scheduleMs, id, ran: 0 });
      return true;
    }
  };
}

let queue;
let pushes;
let ctx;

const alertDoc = () => db.doc(`users/${P}/events/${ID}`);
const read = async () => (await alertDoc().get()).data();
const ofTimer = (timer) => [...queue.tasks.values()].filter((t) => t.timer === timer);
const pushed = (notice) => pushes.filter((p) => p[0] === notice).length;

/** Runs one task at its time (or `at`). */
async function run(task, at = task.scheduleMs) {
  task.ran += 1;
  return HANDLERS[task.timer](ctx, task.data, at);
}

/** Runs, in time order, every task due by `untilMs` that has not run yet,
 * including the ones added while running. */
async function runUntil(untilMs) {
  for (;;) {
    const due = [...queue.tasks.values()]
      .filter((t) => !t.ran && t.scheduleMs <= untilMs)
      .sort((a, b) => a.scheduleMs - b.scheduleMs);
    if (!due.length) return;
    await run(due[0]);
  }
}

const ai = (over = {}) => ({
  eventId: ID, kind: 'VF/VT', tier: 'emergent', caregiver: 'now', source: 'ai',
  detectedAt: T0 - 2000, modelVersion: 'munji-ai-4da96f1', ...over
});
const urgentAsk = (over = {}) => ai({ kind: 'AF/AFL', tier: 'urgent', caregiver: 'ask_patient_first', ...over });
const raise = (data, at = T0) => alerts.raiseAlert(db, P, data, at, { Timestamp });
const answer = (a, at) => alerts.patientAnswer(db, P, { eventId: ID, answer: a }, at, { Timestamp });
const ack = (at) => alerts.ackAlert(db, C1, { patientId: P, eventId: ID }, at, { Timestamp });
const ambulance = (a, at) => alerts.ambulanceAnswer(db, C1, { patientId: P, eventId: ID, answer: a }, at, { Timestamp });

const savedHooks = { ...alerts.hooks };

beforeEach(async () => {
  queue = fakeQueue();
  pushes = [];
  ctx = { db, Timestamp, queue, notify: async (...a) => { pushes.push(a); } };
  alerts.hooks.afterChange = (p, e, b, a) => flow.onChange(ctx, p, e, b, a);
  alerts.hooks.onRepeat = (p, e, d) => flow.onRepeat(ctx, p, e, d);
  await db.recursiveDelete(db.collection('users'));
  await db.doc(`users/${P}`).set({ role: 'patient', fullName: 'Patient Zero', disabled: false, patient: { caregiverIds: [C1] } });
  await db.doc(`users/${C1}`).set({ role: 'caregiver', fullName: 'Alpha One', disabled: false, caregiver: { patientIds: [P] } });
});

afterAll(async () => {
  Object.assign(alerts.hooks, savedHooks);
  await db.recursiveDelete(db.collection('users'));
  await admin.app().delete();
});

// ── what gets added ──

// Expected: an emergent alert adds 15 tasks at sentAt: the check at +1 min,
// the reminder at +2 min, 12 resends at +5..+60 min, the close at
// +60 min 10 s; and the 'alert' push once. Asking adds only the patient
// timeout at askedAt + 30 s, and no push.
// Result: passed on the first run (26 December 2026).
test('the timers an alert gets', async () => {
  await raise(ai());
  expect(queue.tasks.size).toBe(15);
  expect(ofTimer(flow.TIMERS.ambulanceCheck).map((t) => t.scheduleMs)).toEqual([T0 + MIN]);
  expect(ofTimer(flow.TIMERS.ambulanceRemind).map((t) => t.scheduleMs)).toEqual([T0 + 2 * MIN]);
  expect(ofTimer(flow.TIMERS.resend).map((t) => [t.data.n, t.scheduleMs]))
    .toEqual(Array.from({ length: 12 }, (_, i) => [i + 1, T0 + (i + 1) * 5 * MIN]));
  expect(ofTimer(flow.TIMERS.close).map((t) => t.scheduleMs)).toEqual([T0 + 60 * MIN + 10 * SEC]);
  expect(pushes).toEqual([['alert', P, ID]]);

  await alertDoc().delete();
  queue.tasks.clear();
  pushes.length = 0;
  await raise(urgentAsk());
  expect([...queue.tasks.values()].map((t) => [t.timer, t.scheduleMs]))
    .toEqual([[flow.TIMERS.patientTimeout, T0 + 30 * SEC]]);
  expect(pushes).toEqual([]);
});

// ── T1 ──

// Expected: no answer in 30 s: 'sent' with sentAt at the timeout, the
// 'alert' push, and the sent timers added from then. An answer before it:
// the timeout changes nothing ('patient_ok' stays; 'symptoms' keeps its
// own sentAt).
// Result: passed on the first run (26 December 2026).
test('T1: the patient does not answer in 30 s', async () => {
  await raise(urgentAsk());
  await runUntil(T0 + 30 * SEC);
  const d = await read();
  expect(d.status).toBe('sent');
  expect(d.sentAt.toMillis()).toBe(T0 + 30 * SEC);
  expect(pushes).toEqual([['alert', P, ID]]);
  expect(ofTimer(flow.TIMERS.ambulanceCheck).map((t) => t.scheduleMs)).toEqual([T0 + 30 * SEC + MIN]);
  expect(ofTimer(flow.TIMERS.resend)).toHaveLength(12);

  for (const a of ['ok', 'symptoms']) {
    await alertDoc().delete();
    queue.tasks.clear();
    pushes.length = 0;
    await raise(urgentAsk());
    await answer(a, T0 + 10 * SEC);
    const before = await read();
    const [timeout] = ofTimer(flow.TIMERS.patientTimeout);
    const r = await run(timeout);
    expect(r.done).toBe(false);
    expect(await read()).toEqual(before);
    expect(pushed('alert')).toBe(a === 'symptoms' ? 1 : 0);
    expect(pushed('patient_ok')).toBe(a === 'ok' ? 1 : 0);
  }
});

// ── T2 ──

// Expected: without an ack, the resend runs 12 times, sends.count 12 and
// 12 'resend' pushes, then stops (running them again changes nothing).
// With an ack after the third: it stops, sends.count 3.
// Result: passed on the first run (26 December 2026).
test('T2: resends, 12 at most, and they stop on an ack', async () => {
  await raise(ai());
  const resends = ofTimer(flow.TIMERS.resend).sort((a, b) => a.data.n - b.data.n);
  for (const t of resends) await run(t);
  let d = await read();
  expect(d.sends.count).toBe(12);
  expect(d.sends.lastAt.toMillis()).toBe(T0 + 60 * MIN);
  expect(pushed('resend')).toBe(12);
  for (const t of resends) await run(t);
  expect((await read()).sends.count).toBe(12);
  expect(pushed('resend')).toBe(12);

  await alertDoc().delete();
  queue.tasks.clear();
  pushes.length = 0;
  await raise(ai());
  const again = ofTimer(flow.TIMERS.resend).sort((a, b) => a.data.n - b.data.n);
  for (const t of again.slice(0, 3)) await run(t);
  await ack(T0 + 16 * MIN);
  for (const t of again.slice(3)) await run(t);
  d = await read();
  expect(d.sends.count).toBe(3);
  expect(pushed('resend')).toBe(3);
  expect(d.sends.sms).toBe(0);
});

// ── T3 ──

// Expected: the ambulance question once, at a minute. The 997 reminder
// once, at two minutes, when nobody answered or the answer was 'no'. A
// 'yes' first: no reminder.
// Result: passed on the first run (26 December 2026).
test('T3: the ambulance question and the 997 reminder', async () => {
  await raise(ai());
  await runUntil(T0 + 2 * MIN);
  expect(pushed('ambulance_ask')).toBe(1);
  expect(pushed('ambulance_remind')).toBe(1);
  const d = await read();
  expect(d.ambulanceAskedAt.toMillis()).toBe(T0 + MIN);
  expect(d.reminderAt.toMillis()).toBe(T0 + 2 * MIN);

  for (const [a, reminders] of [['no', 1], ['yes', 0]]) {
    await alertDoc().delete();
    queue.tasks.clear();
    pushes.length = 0;
    await raise(ai());
    await runUntil(T0 + MIN);
    await ambulance(a, T0 + 90 * SEC);
    await runUntil(T0 + 2 * MIN);
    expect(pushed('ambulance_ask')).toBe(1);
    expect(pushed('ambulance_remind')).toBe(reminders);
  }
});

// ── T4 ──

// Expected: an hour (and 10 s) out and still open: 'closed', 'timeout',
// closedAt. Closed before ('handled', or 'patient_ok'): the close changes
// nothing.
// Result: passed on the first run (26 December 2026).
test('T4: closed after an hour', async () => {
  await raise(ai());
  await ack(T0 + 3 * MIN);
  const [close] = ofTimer(flow.TIMERS.close);
  await run(close);
  const d = await read();
  expect([d.status, d.closeReason, d.closedAt.toMillis()]).toEqual(['closed', 'timeout', T0 + 60 * MIN + 10 * SEC]);

  await alertDoc().delete();
  queue.tasks.clear();
  await raise(ai());
  await ack(T0 + 3 * MIN);
  await ambulance('yes', T0 + 4 * MIN);
  const handled = await read();
  expect(handled.closeReason).toBe('handled');
  await run(ofTimer(flow.TIMERS.close)[0]);
  expect(await read()).toEqual(handled);

  await alertDoc().delete();
  queue.tasks.clear();
  await raise(urgentAsk());
  await answer('ok', T0 + 10 * SEC);
  const ok = await read();
  await flow.close(ctx, { patientId: P, eventId: ID }, T0 + 61 * MIN);
  expect(await read()).toEqual(ok);
});

// ── T5 ──

// Expected: each timer run twice gives the same alert as once, and no
// extra push.
// Result: passed on the first run (26 December 2026).
test('T5: the same timer twice', async () => {
  await raise(urgentAsk());
  const [timeout] = ofTimer(flow.TIMERS.patientTimeout);
  await run(timeout);
  const once = await read();
  const tasksOnce = queue.tasks.size;
  await run(timeout);
  expect(await read()).toEqual(once);
  expect(queue.tasks.size).toBe(tasksOnce);

  const byTimer = (timer) => ofTimer(timer).sort((a, b) => a.scheduleMs - b.scheduleMs)[0];
  for (const timer of [flow.TIMERS.ambulanceCheck, flow.TIMERS.ambulanceRemind, flow.TIMERS.resend, flow.TIMERS.close]) {
    const t = byTimer(timer);
    await run(t);
    const after = await read();
    const count = pushes.length;
    await run(t);
    expect(await read()).toEqual(after);
    expect(pushes.length).toBe(count);
  }
  expect(pushes.map((p) => p[0])).toEqual(['alert', 'ambulance_ask', 'ambulance_remind', 'resend']);
});

// ── T6 ──

// Expected: a tech alert adds no timer (one 'tech' push); 'patient_ok'
// adds none (one 'patient_ok' push, no 'alert').
// Result: passed on the first run (26 December 2026).
test('T6: no timers for tech or patient_ok', async () => {
  await raise(ai({ kind: 'check_patch', tier: 'tech' }));
  expect(queue.tasks.size).toBe(0);
  expect(pushes).toEqual([['tech', P, ID]]);

  await alertDoc().delete();
  pushes.length = 0;
  await raise(urgentAsk());
  const asked = queue.tasks.size;
  await answer('ok', T0 + 10 * SEC);
  expect(queue.tasks.size).toBe(asked);
  expect(pushes).toEqual([['patient_ok', P, ID]]);
});

// ── T7 ──

// Expected: alert_raise twice: the timers are added once and the 'alert'
// push goes once. If the first call could not add them (the queue was
// down), the second adds them all.
// Result: passed on the first run (26 December 2026).
test('T7: alert_raise twice adds the timers once', async () => {
  await raise(ai());
  const ids = [...queue.tasks.keys()].sort();
  await raise(ai(), T0 + 5 * SEC);
  expect([...queue.tasks.keys()].sort()).toEqual(ids);
  expect(pushes).toEqual([['alert', P, ID]]);

  await alertDoc().delete();
  queue.tasks.clear();
  pushes.length = 0;
  queue.fail = true;
  await expect(raise(ai())).rejects.toMatchObject({ code: 'functions/unavailable' });
  expect(queue.tasks.size).toBe(0);
  queue.fail = false;
  await raise(ai(), T0 + 5 * SEC);
  expect([...queue.tasks.keys()].sort()).toEqual(ids);
  expect(pushes).toEqual([['alert', P, ID]]);
});
