/**
 * Sending an alert's pushes (task 10, part 3) against the Firestore
 * emulator, with a fake FCM.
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

const logger = require('firebase-functions/logger');
const { db, admin, Timestamp, FieldValue } = require('../src/admin');
const alerts = require('../src/alerts');
const flow = require('../src/alertFlow');
const push = require('../src/alertPush');

const P = 'p_patient';
const C_AR = 'c_arabic';
const C_EN = 'c_english';
const C_OUT = 'c_unlinked';
const C_NONE = 'c_no_tokens';
const ID = '0123456789abcdef0123456789abcdef';
const T0 = Date.UTC(2026, 11, 26, 9, 0, 0); // 12:00 in Riyadh

/** FCM: each token answers as `answers` says, success otherwise. */
function fakeMessaging(answers = {}) {
  return {
    calls: [],
    async sendEachForMulticast(m) {
      this.calls.push(m);
      const responses = m.tokens.map((t) => (answers[t] ? { success: false, error: { code: answers[t] } } : { success: true }));
      return {
        responses,
        successCount: responses.filter((r) => r.success).length,
        failureCount: responses.filter((r) => !r.success).length
      };
    }
  };
}

let messaging;
let ctx;
const tokensOf = async (uid) => (await db.doc(`users/${uid}`).get()).data().fcmTokens;
const sentTo = () => messaging.calls.flatMap((c) => c.tokens).sort();

async function seed() {
  await db.doc(`users/${P}`).set({
    role: 'patient', fullName: 'Patient Zero Two', locale: 'ar', fcmTokens: ['tok_patient'], disabled: false,
    patient: { caregiverIds: [C_AR, C_EN, C_NONE] }
  });
  await db.doc(`users/${C_AR}`).set({ role: 'caregiver', fullName: 'Alpha One', locale: 'ar', fcmTokens: ['tok_ar_1', 'tok_ar_2'], disabled: false });
  await db.doc(`users/${C_EN}`).set({ role: 'caregiver', fullName: 'Beta Two', locale: 'en', fcmTokens: ['tok_en_1'], disabled: false });
  await db.doc(`users/${C_NONE}`).set({ role: 'caregiver', fullName: 'Gamma Three', locale: 'en', fcmTokens: [], disabled: false });
  await db.doc(`users/${C_OUT}`).set({ role: 'caregiver', fullName: 'Delta Four', locale: 'en', fcmTokens: ['tok_out'], disabled: false });
}

const raise = (data) => alerts.raiseAlert(db, P, {
  eventId: ID, kind: 'VF/VT', tier: 'emergent', caregiver: 'now', source: 'ai',
  detectedAt: T0 - 2 * 60000, modelVersion: 'munji-ai-4da96f1', ...data
}, T0, { Timestamp });

const savedHooks = { ...alerts.hooks };

beforeEach(async () => {
  jest.restoreAllMocks();
  messaging = fakeMessaging();
  ctx = { db, Timestamp, FieldValue, now: () => T0, get messaging() { return messaging; } };
  ctx.notify = (notice, p, e) => push.notify(ctx, notice, p, e);
  ctx.queue = { enqueue: async () => true };
  alerts.hooks.afterChange = (p, e, b, a) => flow.onChange(ctx, p, e, b, a);
  alerts.hooks.onRepeat = async () => {};
  await db.recursiveDelete(db.collection('users'));
  await seed();
});

afterAll(async () => {
  Object.assign(alerts.hooks, savedHooks);
  await db.recursiveDelete(db.collection('users'));
  await admin.app().delete();
});

// ── P1 ──

// Expected: the alert's push goes to the linked caregivers' tokens only:
// not to the unlinked caregiver, and not to the patient.
// Result: passed on the first run (26 December 2026).
test('P1: only linked caregivers get the push', async () => {
  await raise();
  expect(sentTo()).toEqual(['tok_ar_1', 'tok_ar_2', 'tok_en_1']);
  for (const c of messaging.calls) {
    expect(c.data).toMatchObject({ type: 'munji_alert', notice: 'alert', patientId: P, eventId: ID, kind: 'VF/VT', tier: 'emergent' });
    expect(c.android.notification.channelId).toBe('munji_alerts');
  }
});

// ── P2 ──

// Expected: a token FCM answers registration-token-not-registered is taken
// off its owner's profile; the other tokens stay.
// Result: passed on the first run (26 December 2026).
test('P2: a dead token is removed, the rest stay', async () => {
  messaging = fakeMessaging({ tok_ar_2: 'messaging/registration-token-not-registered' });
  await raise();
  expect(await tokensOf(C_AR)).toEqual(['tok_ar_1']);
  expect(await tokensOf(C_EN)).toEqual(['tok_en_1']);
  expect(await tokensOf(C_OUT)).toEqual(['tok_out']);
});

// ── P3 ──

// Expected: each caregiver gets the text in their own language, with the
// patient's first name only and the alert's time in Riyadh (11:58).
// Result: passed on the first run (26 December 2026).
test('P3: in each caregiver\'s language, first name, Riyadh time', async () => {
  await raise();
  const byToken = Object.fromEntries(messaging.calls.map((c) => [c.tokens[0], c.notification]));
  expect(byToken.tok_ar_1).toEqual({ title: 'تنبيه طارئ: Patient', body: 'نبض خطير يهدد الحياة، الساعة 11:58 ص' });
  expect(byToken.tok_en_1).toEqual({ title: 'Emergency alert: Patient', body: 'Life-threatening heartbeat, at 11:58 AM' });
  const all = JSON.stringify(messaging.calls);
  expect(all).not.toContain('Zero');
});

// ── P4 ──

// Expected: after the alert, its resend and the 997 reminder, sends.sms is
// still 0, and FCM is the only thing called.
// Result: passed on the first run (26 December 2026).
test('P4: no SMS goes out', async () => {
  await raise();
  await flow.resend(ctx, { patientId: P, eventId: ID, n: 1 }, T0 + 5 * 60000);
  await flow.ambulanceRemind(ctx, { patientId: P, eventId: ID }, T0 + 2 * 60000);
  const d = (await db.doc(`users/${P}/events/${ID}`).get()).data();
  expect(d.sends).toMatchObject({ count: 1, sms: 0 });
  expect(messaging.calls.map((c) => c.data.notice)).toEqual(['alert', 'alert', 'resend', 'resend', 'ambulance_remind', 'ambulance_remind']);
});

// ── P5 ──

// Expected: a caregiver with no token: nothing fails, the others get it,
// and one log line says no-tokens (no token, no name in it).
// Result: passed on the first run (26 December 2026).
test('P5: a caregiver without tokens', async () => {
  const info = jest.spyOn(logger, 'info');
  const report = await push.notify(ctx, 'alert', P, ID).catch((e) => e);
  expect(report).toMatchObject({ caregivers: 0 }); // no alert yet: nothing
  await raise();
  const lines = info.mock.calls.filter((c) => c[1] && c[1].code === 'no-tokens');
  expect(lines).toHaveLength(1);
  expect(lines[0][1]).toEqual({ eventId: ID, kind: 'VF/VT', notice: 'alert', code: 'no-tokens' });
  expect(sentTo()).toEqual(['tok_ar_1', 'tok_ar_2', 'tok_en_1']);
});
