/**
 * The four alert functions against the Firestore emulator. The mock
 * Firestore cannot show that the first of two transactions wins; this can.
 *
 *   cd munji-backend2
 *   npm run test:alerts
 *
 * which wraps this file in `firebase emulators:exec --only firestore`.
 *
 * Above each test: what it should do, written before the first run. Below
 * the expectation: what the run gave.
 */
process.env.GCLOUD_PROJECT = process.env.GCLOUD_PROJECT || 'munji-dev';
if (!process.env.FIRESTORE_EMULATOR_HOST) {
  throw new Error('Run through `npm run test:alerts` so the emulator is up.');
}

const { db, admin, Timestamp } = require('../src/admin');
const alerts = require('../src/alerts');
const callables = require('../src/alertCallables');

const deps = { Timestamp };
const P = 'p_patient';
const C1 = 'c_first';
const C2 = 'c_second';
const C3 = 'c_unlinked';
const ID = '0123456789abcdef0123456789abcdef';
const T0 = Date.UTC(2026, 11, 24, 9, 0, 0);

const alertDoc = (id = ID) => db.doc(`users/${P}/events/${id}`);
const read = async (id = ID) => (await alertDoc(id).get()).data();

const ai = (over = {}) => ({
  eventId: ID, kind: 'VF/VT', tier: 'emergent', caregiver: 'now', source: 'ai',
  detectedAt: T0 - 2000, modelVersion: 'munji-ai-4da96f1', hrAtEvent: 190, ...over
});
const urgentAsk = (over = {}) => ai({ kind: 'AF/AFL', tier: 'urgent', caregiver: 'ask_patient_first', hrAtEvent: 132, ...over });
const sos = (over = {}) => ({
  eventId: ID, kind: 'sos', tier: 'emergent', caregiver: 'now', source: 'sos', detectedAt: T0 - 2000, ...over
});

const raise = (data, at = T0) => alerts.raiseAlert(db, P, data, at, deps);
const answer = (a, at = T0 + 10000) => alerts.patientAnswer(db, P, { eventId: ID, answer: a }, at, deps);
const ack = (who, at = T0 + 20000) => alerts.ackAlert(db, who, { patientId: P, eventId: ID }, at, deps);
const ambulance = (who, a, at = T0 + 30000) =>
  alerts.ambulanceAnswer(db, who, { patientId: P, eventId: ID, answer: a }, at, deps);

async function expectError(promise, code, message) {
  await expect(promise).rejects.toMatchObject({ code, message });
}

async function seedUsers() {
  await db.doc(`users/${P}`).set({
    role: 'patient', fullName: 'Patient Zero', disabled: false,
    patient: { caregiverIds: [C1, C2] }
  });
  await db.doc(`users/${C1}`).set({ role: 'caregiver', fullName: 'Alpha One', disabled: false, caregiver: { patientIds: [P] } });
  await db.doc(`users/${C2}`).set({ role: 'caregiver', fullName: 'Beta Two', disabled: false, caregiver: { patientIds: [P] } });
  await db.doc(`users/${C3}`).set({ role: 'caregiver', fullName: 'Gamma Three', disabled: false, caregiver: { patientIds: [] } });
}

/** An alert strip's document, as onRecordingUploaded writes it. */
const strip = (id, createdAtMs, eventId = ID) => db.doc(`users/${P}/recordings/${id}`).set({
  kind: 'event', eventId, saved: false, createdAt: Timestamp.fromMillis(createdAtMs)
});

beforeEach(async () => {
  jest.restoreAllMocks();
  await db.recursiveDelete(db.collection('users'));
  await seedUsers();
});

afterAll(async () => {
  await db.recursiveDelete(db.collection('users'));
  await admin.app().delete();
});

// ── A1 ──

// Expected: one document; the second reply equals the first; createdAt
// still T0 after the second call.
// Result: passed on the first run (24 December 2026).
test('A1: the same id twice is the same alert', async () => {
  const first = await raise(ai());
  const second = await raise(ai({ kind: 'AF/AFL', tier: 'urgent' }), T0 + 5000);
  expect(second).toEqual(first);
  const all = await db.collection(`users/${P}/events`).get();
  expect(all.size).toBe(1);
  const d = await read();
  expect(d.createdAt.toMillis()).toBe(T0);
  expect(d.kind).toBe('VF/VT');
});

// ── A2 ──

// Expected: detected an hour and a second before: failed-precondition and
// no document. 59 minutes before: accepted.
// Result: passed on the first run (24 December 2026).
test('A2: older than an hour is refused, 59 minutes is not', async () => {
  await expectError(raise(ai({ detectedAt: T0 - 3601000 })), 'failed-precondition', 'too-old');
  expect((await alertDoc().get()).exists).toBe(false);

  const r = await raise(ai({ detectedAt: T0 - 59 * 60000 }));
  expect(r.status).toBe('sent');
  expect((await read()).detectedAt.toMillis()).toBe(T0 - 59 * 60000);
});

// ── A3 ──

// Expected: no sign-in: unauthenticated. A caregiver raising: permission-
// denied. An unlinked caregiver's ack or ambulance: permission-denied, and
// the alert unchanged.
// Result: passed on the first run (24 December 2026).
test('A3: who may call', async () => {
  await expectError(callables.alert_raise.run({ data: ai(), auth: undefined }), 'unauthenticated', 'sign-in');
  await expectError(callables.alert_ack.run({ data: { patientId: P, eventId: ID }, auth: undefined }), 'unauthenticated', 'sign-in');
  await expectError(alerts.raiseAlert(db, C1, ai(), T0, deps), 'permission-denied', 'not-patient');
  expect((await alertDoc().get()).exists).toBe(false);

  await raise(ai());
  const before = await read();
  await expectError(ack(C3), 'permission-denied', 'not-linked');
  await expectError(ambulance(C3, 'yes'), 'permission-denied', 'not-linked');
  expect(await read()).toEqual(before);
});

// ── A4 ──

// Expected: two linked caregivers ack at once: one ack.by; both replies
// carry the winner's by and byName (first name only).
// Result: passed on the first run (24 December 2026).
test('A4: two acks at once, the first wins', async () => {
  await raise(ai());
  const [a, b] = await Promise.all([ack(C1), ack(C2)]);
  const d = await read();
  expect([C1, C2]).toContain(d.ack.by);
  const name = d.ack.by === C1 ? 'Alpha' : 'Beta';
  expect(d.ack.byName).toBe(name);
  expect(d.status).toBe('acknowledged');
  for (const r of [a, b]) {
    expect(r.ack.by).toBe(d.ack.by);
    expect(r.ack.byName).toBe(name);
    expect(r.status).toBe('acknowledged');
  }
});

// ── A5 ──

// Expected: once the alert is 'sent' (after symptoms, or an emergent one),
// an answer changes nothing and the reply is the current state.
// Result: passed on the first run (24 December 2026).
test('A5: an answer after sent changes nothing', async () => {
  await raise(urgentAsk());
  const r1 = await answer('symptoms');
  expect(r1.status).toBe('sent');
  const sent = await read();
  expect(sent.patient.answer).toBe('symptoms');
  expect(sent.sentAt.toMillis()).toBe(T0 + 10000);

  const r2 = await answer('ok', T0 + 15000);
  expect(r2).toEqual({ status: 'sent', closeReason: null, ack: null, ambulance: null });
  expect(await read()).toEqual(sent);

  await alertDoc().delete();
  await raise(ai());
  const emergent = await read();
  expect((await answer('ok')).status).toBe('sent');
  expect(await read()).toEqual(emergent);
});

// Expected: 'ok' while asking closes it patient_ok, with closedAt and the
// answer. No alert: not-found.
// Result: passed on the first run (24 December 2026).
test('A5b: ok while asking closes it; no alert is not-found', async () => {
  await expectError(answer('ok'), 'not-found', 'no-alert');
  await raise(urgentAsk());
  const r = await answer('ok');
  expect(r).toEqual({ status: 'patient_ok', closeReason: 'patient_ok', ack: null, ambulance: null });
  const d = await read();
  expect(d.closedAt.toMillis()).toBe(T0 + 10000);
  expect(d.patient).toMatchObject({ answer: 'ok' });
  expect(d.patient.askedAt.toMillis()).toBe(T0);
  expect(d.patient.answeredAt.toMillis()).toBe(T0 + 10000);
  expect(d.sentAt).toBeNull();
});

// ── A6 ──

// Expected: a strip there before the alert: stripId is its id (the oldest
// of two). No strip: null. alert_raise again after an even older strip
// appears: stripId unchanged.
// Result: passed on the first run (24 December 2026).
test('A6: a strip that came first is linked by alert_raise', async () => {
  await strip('strip_newer_0001', T0 - 1000);
  await strip('strip_older_0001', T0 - 2000);
  await strip('strip_other_0001', T0 - 9000, 'ffffffffffffffffffffffffffffffff');
  await raise(ai());
  expect((await read()).stripId).toBe('strip_older_0001');

  await strip('strip_oldest_001', T0 - 5000);
  await raise(ai(), T0 + 1000);
  expect((await read()).stripId).toBe('strip_older_0001');
});

// Expected (covered by A6's comment above): no strip, stripId null.
// Result: passed on the first run (24 December 2026).
test('A6b: no strip, stripId null', async () => {
  await raise(ai());
  expect((await read()).stripId).toBeNull();
});

// ── A7 ──

// Expected: as the first-state table: emergent 'sent' with sentAt; sos the
// same with source 'sos' and no modelVersion; urgent asking
// 'asking_patient' with patient.askedAt and no sentAt; urgent now 'sent';
// tech 'notified' with closedAt. Each with its source, flow and tier.
// Result: passed on the first run (24 December 2026).
test('A7: the first state of each kind of alert', async () => {
  const ids = ['a'.repeat(32), 'b'.repeat(32), 'c'.repeat(32), 'd'.repeat(32), 'e'.repeat(32)];
  await raise(ai({ eventId: ids[0] }));
  await raise(sos({ eventId: ids[1] }));
  await raise(urgentAsk({ eventId: ids[2] }));
  await raise(urgentAsk({ eventId: ids[3], caregiver: 'now' }));
  await raise(ai({ eventId: ids[4], kind: 'check_patch', tier: 'tech', hrAtEvent: undefined }));
  const [e, s, ask, now, tech] = await Promise.all(ids.map(read));

  const ms = (t) => (t === null ? null : t.toMillis());
  const shape = (d) => ({
    status: d.status, source: d.source, flow: d.flow, tier: d.tier,
    sentAt: ms(d.sentAt), closedAt: ms(d.closedAt), askedAt: d.patient && ms(d.patient.askedAt)
  });
  expect(shape(e)).toEqual({ status: 'sent', source: 'ai', flow: 'now', tier: 'emergent', sentAt: T0, closedAt: null, askedAt: null });
  expect(shape(s)).toEqual({ status: 'sent', source: 'sos', flow: 'now', tier: 'emergent', sentAt: T0, closedAt: null, askedAt: null });
  expect(shape(ask)).toEqual({ status: 'asking_patient', source: 'ai', flow: 'ask_patient_first', tier: 'urgent', sentAt: null, closedAt: null, askedAt: T0 });
  expect(shape(now)).toEqual({ status: 'sent', source: 'ai', flow: 'now', tier: 'urgent', sentAt: T0, closedAt: null, askedAt: null });
  expect(shape(tech)).toEqual({ status: 'notified', source: 'ai', flow: 'now', tier: 'tech', sentAt: null, closedAt: T0, askedAt: null });

  expect(e).toMatchObject({ kind: 'VF/VT', modelVersion: 'munji-ai-4da96f1', hrAtEvent: 190 });
  expect(s).toMatchObject({ kind: 'sos', modelVersion: null, hrAtEvent: null });
  expect(ask.patient).toMatchObject({ answer: null, answeredAt: null });
  for (const d of [e, s, ask, now, tech]) {
    expect(d.createdAt.toMillis()).toBe(T0);
    expect(d.detectedAt.toMillis()).toBe(T0 - 2000);
    expect(d.sends).toEqual({ count: 0, lastAt: null, sms: 0 });
    expect([d.ack, d.ambulance, d.stripId, d.closeReason]).toEqual([null, null, null, null]);
  }
});

// ── A8 ──

// Expected: emergent with ask_patient_first is accepted, flow 'now',
// status 'sent'.
// Result: passed on the first run (24 December 2026).
test('A8: an emergent alert never asks the patient first', async () => {
  const r = await raise(ai({ caregiver: 'ask_patient_first' }));
  expect(r.status).toBe('sent');
  expect(await read()).toMatchObject({ flow: 'now', status: 'sent', tier: 'emergent' });
});

// ── A9 ──

// Expected: invalid-argument for an upper-case id, a 31-character id, an
// unknown kind and poor_signal, and no document. A wrong modelVersion:
// accepted, modelVersion null.
// Result: passed on the first run (24 December 2026).
test('A9: bad requests, and a bad modelVersion', async () => {
  await expectError(raise(ai({ eventId: ID.toUpperCase() })), 'invalid-argument', 'bad-event-id');
  await expectError(raise(ai({ eventId: ID.slice(1) })), 'invalid-argument', 'bad-event-id');
  await expectError(raise(ai({ kind: 'NSVT' })), 'invalid-argument', 'bad-kind');
  await expectError(raise(ai({ kind: 'poor_signal', tier: 'tech' })), 'invalid-argument', 'bad-kind');
  await expectError(raise(ai({ kind: 'small_signal', tier: 'tech' })), 'invalid-argument', 'bad-kind');
  expect((await db.collection(`users/${P}/events`).get()).size).toBe(0);

  const r = await raise(ai({ modelVersion: 'not a version!' }));
  expect(r.status).toBe('sent');
  expect((await read()).modelVersion).toBeNull();
});

// ── A10 ──

// Expected: 'yes' after ack: closed, handled. 'yes' before ack, then ack:
// closed, handled. 'no' after ack: stays acknowledged. A second answer, or
// an ack on a closed alert, changes nothing.
// Result: passed on the first run (24 December 2026).
test('A10: ack and ambulance close an alert', async () => {
  await raise(ai());
  await ack(C1);
  const r = await ambulance(C2, 'yes');
  expect(r).toMatchObject({ status: 'closed', closeReason: 'handled' });
  expect(r.ambulance).toMatchObject({ answer: 'yes', by: C2, byName: 'Beta' });
  const closed = await read();
  expect(closed.closedAt.toMillis()).toBe(T0 + 30000);
  expect((await ack(C2, T0 + 40000)).ack.by).toBe(C1);
  expect((await ambulance(C1, 'no', T0 + 40000)).ambulance.answer).toBe('yes');
  expect(await read()).toEqual(closed);

  await alertDoc().delete();
  await raise(ai());
  const early = await ambulance(C1, 'yes', T0 + 10000);
  expect(early).toMatchObject({ status: 'sent', closeReason: null });
  const late = await ack(C2, T0 + 20000);
  expect(late).toMatchObject({ status: 'closed', closeReason: 'handled' });
  expect((await read()).closedAt.toMillis()).toBe(T0 + 20000);

  await alertDoc().delete();
  await raise(ai());
  await ack(C1);
  const no = await ambulance(C1, 'no');
  expect(no).toMatchObject({ status: 'acknowledged', closeReason: null });
  expect(no.ambulance.answer).toBe('no');
  expect((await ambulance(C2, 'yes', T0 + 40000)).ambulance).toMatchObject({ answer: 'no', by: C1 });
  expect((await read()).status).toBe('acknowledged');
});

// Expected: a linked caregiver and no alert: not-found. A tech alert: ack
// and ambulance change nothing.
// Result: passed on the first run (24 December 2026).
test('A10b: no alert, and a tech alert', async () => {
  await expectError(ack(C1), 'not-found', 'no-alert');
  await raise(ai({ kind: 'check_patch', tier: 'tech' }));
  const before = await read();
  expect((await ack(C1)).status).toBe('notified');
  expect((await ambulance(C1, 'yes')).ambulance).toBeNull();
  expect(await read()).toEqual(before);
});

// ── A11 ──

// Expected: every function's reply has status, closeReason, ack and
// ambulance only, and `at` is a number.
// Result: passed on the first run (24 December 2026).
test('A11: the reply of all four', async () => {
  const keys = (r) => Object.keys(r).sort();
  const four = ['ack', 'ambulance', 'closeReason', 'status'];
  expect(keys(await raise(urgentAsk()))).toEqual(four);
  expect(keys(await answer('symptoms'))).toEqual(four);
  const a = await ack(C1);
  expect(keys(a)).toEqual(four);
  expect(a.ack).toEqual({ by: C1, byName: 'Alpha', at: T0 + 20000 });
  const b = await ambulance(C2, 'no');
  expect(keys(b)).toEqual(four);
  expect(b.ambulance).toEqual({ answer: 'no', by: C2, byName: 'Beta', at: T0 + 30000 });
  expect(typeof b.ack.at).toBe('number');
});

// ── afterChange ──

// Expected: called once for each change, with the document before (null
// for a new alert) and after; not called when nothing changed.
// Result: passed on the first run (24 December 2026).
test('afterChange: once per change, never for none', async () => {
  const spy = jest.spyOn(alerts.hooks, 'afterChange');
  await raise(urgentAsk());                  // change
  await raise(urgentAsk(), T0 + 1000);       // none
  await answer('symptoms');                  // change
  await answer('ok');                        // none
  await ack(C1);                             // change
  await ack(C2);                             // none
  await ambulance(C2, 'yes');                // change (closes)
  await ambulance(C1, 'no');                 // none
  expect(spy).toHaveBeenCalledTimes(4);

  const [raised, answered, acked, closed] = spy.mock.calls;
  expect(raised.slice(0, 3)).toEqual([P, ID, null]);
  expect(raised[3].status).toBe('asking_patient');
  expect([answered[2].status, answered[3].status]).toEqual(['asking_patient', 'sent']);
  expect([acked[2].status, acked[3].status]).toEqual(['sent', 'acknowledged']);
  expect([closed[2].status, closed[3].status]).toEqual(['acknowledged', 'closed']);
});
