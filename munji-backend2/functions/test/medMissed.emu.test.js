/**
 * The missed-dose check (dec27, part 3) against the Firestore emulator,
 * with a fake FCM.
 *
 *   cd munji-backend2
 *   npm run test:meds
 *
 * Above each test: what it should do, written before the first run. Below
 * the expectation: what the run gave.
 */
process.env.GCLOUD_PROJECT = process.env.GCLOUD_PROJECT || 'munji-dev';
if (!process.env.FIRESTORE_EMULATOR_HOST) {
  throw new Error('Run through `npm run test:meds` so the emulator is up.');
}
// Transactions on the emulator can take seconds on a cold start.
jest.setTimeout(20000);

const logger = require('firebase-functions/logger');
const { db, admin, Timestamp, FieldValue } = require('../src/admin');
const { checkMissed } = require('../src/medMissed');

const P = 'p_patient';
const C_AR = 'c_arabic';
const C_EN = 'c_english';
const C_OUT = 'c_unlinked';
const KEY = 'aspirin100mg';
const DOSE = `${P}_${KEY}_20261226_0800`;
const MIN = 60 * 1000;
// Saturday 26 Dec 2026, Riyadh (UTC+3)
const riyadh = (h, mi) => Date.UTC(2026, 11, 26, h - 3, mi);

function fakeMessaging() {
  return {
    calls: [],
    async sendEachForMulticast(m) {
      this.calls.push(m);
      const responses = m.tokens.map(() => ({ success: true }));
      return { responses, successCount: responses.length, failureCount: 0 };
    }
  };
}

let messaging;
let ctx;
let lines;
const sentTo = () => messaging.calls.flatMap((c) => c.tokens).sort();
const dose = async (id = DOSE) => (await db.doc(`medDoses/${id}`).get()).data();

async function wipe() {
  for (const c of ['users', 'medAlarms', 'medDoses']) await db.recursiveDelete(db.collection(c));
}

async function seed({ timeZone = 'Asia/Riyadh' } = {}) {
  await db.doc(`users/${P}`).set({
    role: 'patient', fullName: 'Delta Four Five', locale: 'ar', fcmTokens: ['tok_patient'],
    ...(timeZone ? { timeZone } : {}),
    patient: { caregiverIds: [C_AR, C_EN] }
  });
  await db.doc(`users/${C_AR}`).set({ role: 'caregiver', fullName: 'Alpha One', locale: 'ar', fcmTokens: ['tok_ar'] });
  await db.doc(`users/${C_EN}`).set({ role: 'caregiver', fullName: 'Beta Two', locale: 'en', fcmTokens: ['tok_en'] });
  await db.doc(`users/${C_OUT}`).set({ role: 'caregiver', fullName: 'Gamma Three', locale: 'en', fcmTokens: ['tok_out'] });
  await db.doc(`medAlarms/${P}_${KEY}`).set({
    patientId: P, medKey: KEY, medName: 'Aspirin 100 mg', dose: '1 tablet', timeLocal: '08:00',
    repeatDays: [0, 1, 2, 3, 4, 5, 6], enabled: true, createdBy: P,
    updatedAt: Timestamp.fromMillis(Date.UTC(2026, 10, 1))
  });
}

beforeEach(async () => {
  await wipe();
  await seed();
  messaging = fakeMessaging();
  ctx = { db, FieldValue, Timestamp, messaging };
  lines = [];
  for (const level of ['info', 'warn', 'error']) {
    jest.spyOn(logger, level).mockImplementation((msg, fields) => lines.push([msg, fields]));
  }
});

afterEach(() => jest.restoreAllMocks());

afterAll(async () => {
  await wipe();
  await admin.app().delete();
});

// M1: an 08:00 Riyadh dose, not recorded, checked at 08:31 → one push to
// each linked caregiver (tok_ar, tok_en: not the unlinked one, not the
// patient), and the dose record has missedNotifiedAt = 08:31 with its
// patientId, medKey, scheduledAt 05:00 UTC and expireAt 90 days later.
// Result: passed on the first run (27 Dec 2026).
test('M1: missed at 08:31 → one push to the linked caregivers', async () => {
  const report = await checkMissed(ctx, riyadh(8, 31));
  expect(report).toEqual({ medicines: 1, due: 1, told: 1, skipped: 0, failed: 0 });
  expect(sentTo()).toEqual(['tok_ar', 'tok_en']);
  expect(messaging.calls).toHaveLength(2);
  const d = await dose();
  expect(d.missedNotifiedAt.toMillis()).toBe(riyadh(8, 31));
  expect(d.scheduledAt.toMillis()).toBe(Date.UTC(2026, 11, 26, 5, 0));
  expect(d.expireAt.toMillis()).toBe(Date.UTC(2026, 11, 26, 5, 0) + 90 * 24 * 60 * MIN);
  expect(d).toMatchObject({ patientId: P, medKey: KEY });
  expect(d.takenAt).toBeUndefined();
});

// M2: checked again at 08:36 → no second push; missedNotifiedAt stays 08:31.
// Result: passed on the first run (27 Dec 2026).
test('M2: checked again at 08:36 → no second push', async () => {
  await checkMissed(ctx, riyadh(8, 31));
  const report = await checkMissed(ctx, riyadh(8, 36));
  expect(report).toMatchObject({ due: 1, told: 0, skipped: 1 });
  expect(messaging.calls).toHaveLength(2);
  expect((await dose()).missedNotifiedAt.toMillis()).toBe(riyadh(8, 31));
});

// M3: recorded as taken at 08:10 → at 08:31 no push, and missedNotifiedAt
// is not written.
// Result: passed on the first run (27 Dec 2026).
test('M3: taken at 08:10 → no push', async () => {
  await db.doc(`medDoses/${DOSE}`).set({
    patientId: P, medKey: KEY, scheduledAt: Timestamp.fromMillis(riyadh(8, 0)),
    expireAt: Timestamp.fromMillis(riyadh(8, 0) + 90 * 24 * 60 * MIN),
    takenAt: Timestamp.fromMillis(riyadh(8, 10)), takenBy: P, takenByRole: 'patient'
  });
  const report = await checkMissed(ctx, riyadh(8, 31));
  expect(report).toMatchObject({ due: 1, told: 0, skipped: 1 });
  expect(messaging.calls).toHaveLength(0);
  expect((await dose()).missedNotifiedAt).toBeUndefined();
});

// M8: the text is in each caregiver's language, with the first name only
// and no medicine: ar "جرعة دواء فاتت: Delta" / "موعدها الساعة 8:00 ص،
// وما انسجلت."; en "Missed dose: Delta" / "Due at 8:00 AM, not marked as
// taken." data is {type: munji_med, notice: med_missed, patientId}, no dose
// id. Channel munji_alerts, normal priority. No log line holds a name or
// the medicine.
// Result: passed on the first run (27 Dec 2026).
test('M8: each caregiver\'s language, first name only, no medicine', async () => {
  await checkMissed(ctx, riyadh(8, 31));
  const by = (t) => messaging.calls.find((c) => c.tokens.includes(t));
  expect(by('tok_ar').notification).toEqual({
    title: 'جرعة دواء فاتت: Delta', body: 'موعدها الساعة 8:00 ص، وما انسجلت.'
  });
  expect(by('tok_en').notification).toEqual({
    title: 'Missed dose: Delta', body: 'Due at 8:00 AM, not marked as taken.'
  });
  for (const c of messaging.calls) {
    expect(c.data).toEqual({ type: 'munji_med', notice: 'med_missed', patientId: P });
    expect(c.android).toMatchObject({ priority: 'normal', notification: { channelId: 'munji_alerts', priority: 'default' } });
    expect(c.apns.headers['apns-priority']).toBe('5');
    expect(JSON.stringify(c)).not.toMatch(/aspirin|Aspirin|Four|Five/);
  }
  expect(JSON.stringify(lines)).not.toMatch(/aspirin|Aspirin|Delta|Alpha|Beta|tok_/);
  expect(lines.some(([m]) => m === 'med push')).toBe(true);
});

// M7 on the server: the patient's timeZone is Asia/Dubai → the 08:00 dose
// is due at 04:00 UTC: told at 04:31 UTC (08:31 in Dubai), and the
// caregivers read "8:00", the patient's clock.
// Result: passed on the first run (27 Dec 2026).
test('M7: a Dubai patient is told on Dubai\'s clock', async () => {
  await db.doc(`users/${P}`).update({ timeZone: 'Asia/Dubai' });
  expect(await checkMissed(ctx, Date.UTC(2026, 11, 26, 4, 29))).toMatchObject({ told: 0 });
  expect(await checkMissed(ctx, Date.UTC(2026, 11, 26, 4, 31))).toMatchObject({ told: 1 });
  expect((await dose()).scheduledAt.toMillis()).toBe(Date.UTC(2026, 11, 26, 4, 0));
  expect(messaging.calls.find((c) => c.tokens.includes('tok_en')).notification.body)
    .toBe('Due at 8:00 AM, not marked as taken.');
});

// No timeZone → Riyadh, and one log line "no-timezone" with the uid only.
// Result: passed on the first run (27 Dec 2026).
test('no timeZone → Riyadh, and a log line', async () => {
  await db.doc(`users/${P}`).update({ timeZone: FieldValue.delete() });
  expect(await checkMissed(ctx, riyadh(8, 31))).toMatchObject({ told: 1 });
  expect(lines).toContainEqual(['med missed', { patientId: P, code: 'no-timezone' }]);
});

// M6 on the server: switched off, or not on today's day → no push, nothing
// written.
// Result: passed on the first run (27 Dec 2026).
test('M6: switched off or not today → nothing', async () => {
  await db.doc(`medAlarms/${P}_${KEY}`).update({ enabled: false });
  expect(await checkMissed(ctx, riyadh(8, 31))).toMatchObject({ medicines: 0, due: 0 });
  await db.doc(`medAlarms/${P}_${KEY}`).update({ enabled: true, repeatDays: [0, 1, 2, 3, 4, 5] });
  expect(await checkMissed(ctx, riyadh(8, 31))).toMatchObject({ medicines: 1, due: 0 });
  expect(messaging.calls).toHaveLength(0);
  expect(await dose()).toBeUndefined();
});
