/**
 * MUNJI — account flow tests
 *
 * Runs against the emulator with the real deployed rules, so a profile
 * that these tests accept is one the live database would also accept.
 *
 *   npm run emu          (one terminal)
 *   npx jest             (another)
 */

// The functions' deleteAccount (D7 to D12) reads these when it is required.
process.env.GCLOUD_PROJECT = process.env.GCLOUD_PROJECT || 'munji-dev';
process.env.FIRESTORE_EMULATOR_HOST = process.env.FIRESTORE_EMULATOR_HOST || '127.0.0.1:8080';
process.env.FIREBASE_AUTH_EMULATOR_HOST = process.env.FIREBASE_AUTH_EMULATOR_HOST || '127.0.0.1:9099';
process.env.ECG_BUCKET = process.env.ECG_BUCKET || 'munji-dev.firebasestorage.app';
// Transactions and the auth emulator can take seconds on a cold start.
jest.setTimeout(20000);

const { initializeApp, deleteApp } = require('firebase/app');
const admin = require('firebase-admin');
const { getAuth, connectAuthEmulator, signOut } = require('firebase/auth');
const { getFirestore, connectFirestoreEmulator, doc, getDoc } = require('firebase/firestore');

const {
  signUp, signIn, repairProfile, getProfile, validate, AccountError
} = require('../src/accounts');

let app, auth, db;
let fn; // the functions' own Admin SDK, required by the deletion tests

const PATIENT = {
  email: 'test.patient@munji.co',
  password: 'Test1234!',
  fullName: 'Test Patient',
  phone: '+966512345678',
  locale: 'ar',
  role: 'patient'
};

const CAREGIVER = {
  email: 'test.caregiver@munji.co',
  password: 'Test1234!',
  fullName: 'Test Caregiver',
  phone: '+966512345679',
  locale: 'en',
  role: 'caregiver'
};

beforeAll(async () => {
  process.env.FIRESTORE_EMULATOR_HOST = '127.0.0.1:8080';
  process.env.FIREBASE_AUTH_EMULATOR_HOST = '127.0.0.1:9099';
  if (!admin.apps.length) admin.initializeApp({ projectId: 'munji-dev' });

  app = initializeApp({ projectId: 'munji-dev', apiKey: 'fake-api-key' }, 'accounts-test');
  auth = getAuth(app);
  db = getFirestore(app);
  connectAuthEmulator(auth, 'http://127.0.0.1:9099', { disableWarnings: true });
  connectFirestoreEmulator(db, '127.0.0.1', 8080);
});

afterAll(async () => {
  if (app) await deleteApp(app);
  await Promise.all(admin.apps.map(a => a && a.delete()));
  if (fn) await fn.admin.app().delete();
});

beforeEach(async () => {
  // the auth emulator exposes a wipe endpoint; keeps runs independent
  await fetch(
    'http://127.0.0.1:9099/emulator/v1/projects/munji-dev/accounts',
    { method: 'DELETE' }
  );
  await signOut(auth).catch(() => {});
});

// ------------------------------------------------------- local validation

test('rejects a local phone number', () => {
  expect(() => validate({ ...PATIENT, phone: '0512345678' }))
    .toThrow(/international format/);
});

test('rejects an unsupported role', () => {
  expect(() => validate({ ...PATIENT, role: 'doctor' }))
    .toThrow(/patient or caregiver/);
});

test('rejects an unsupported locale', () => {
  expect(() => validate({ ...PATIENT, locale: 'fr' })).toThrow(/ar or en/);
});

test('rejects a short password', () => {
  expect(() => validate({ ...PATIENT, password: 'abc' })).toThrow(/8 characters/);
});

test('accepts a valid patient', () => {
  expect(() => validate(PATIENT)).not.toThrow();
});

// -------------------------------------------------------------- sign-up

test('patient sign-up creates the account and the profile', async () => {
  const { uid } = await signUp(auth, db, PATIENT);
  const snap = await getDoc(doc(db, 'users', uid));

  expect(snap.exists()).toBe(true);
  const d = snap.data();
  expect(d.role).toBe('patient');
  expect(d.fullName).toBe('Test Patient');
  expect(d.phone).toBe('+966512345678');
  expect(d.disabled).toBe(false);
  expect(d.patient.emergencyNumber).toBe('911');
});

test('a new patient starts with no caregivers', async () => {
  const { uid } = await signUp(auth, db, PATIENT);
  const d = (await getDoc(doc(db, 'users', uid))).data();
  expect(d.patient.caregiverIds).toEqual([]);
});

test('caregiver sign-up creates the caregiver shape', async () => {
  const { uid } = await signUp(auth, db, CAREGIVER);
  const d = (await getDoc(doc(db, 'users', uid))).data();

  expect(d.role).toBe('caregiver');
  expect(d.caregiver.patientIds).toEqual([]);
  expect(d.patient).toBeUndefined();
});

test('sign-up is refused before the account is created when input is bad', async () => {
  await expect(signUp(auth, db, { ...PATIENT, phone: '0512345678' }))
    .rejects.toThrow(AccountError);
  expect(auth.currentUser).toBeNull();
});

test('the same email cannot be used twice', async () => {
  await signUp(auth, db, PATIENT);
  await signOut(auth);
  await expect(signUp(auth, db, PATIENT)).rejects.toThrow();
});

// -------------------------------------------------------------- sign-in

test('sign-in returns the profile', async () => {
  await signUp(auth, db, PATIENT);
  await signOut(auth);

  const { profile } = await signIn(auth, db, PATIENT.email, PATIENT.password);
  expect(profile.role).toBe('patient');
  expect(profile.fullName).toBe('Test Patient');
});

test('sign-in fails with a wrong password', async () => {
  await signUp(auth, db, PATIENT);
  await signOut(auth);
  await expect(signIn(auth, db, PATIENT.email, 'WrongPass1!')).rejects.toThrow();
});

// ------------------------------------------------------- profile repair

test('an account without a profile can be repaired', async () => {
  const { uid } = await signUp(auth, db, PATIENT);

  // Simulate the rollback itself failing: the Auth account survives but the
  // profile does not. The client cannot delete it — `allow delete: if false`
  // — so this uses the Admin SDK, which bypasses rules exactly as the real
  // rollback path does. The earlier REST attempt reported success without
  // deleting anything, which is why the assertion below now verifies it.
  await admin.firestore().doc(`users/${uid}`).delete();
  expect(await getProfile(db, uid)).toBeNull();

  await expect(signIn(auth, db, PATIENT.email, PATIENT.password))
    .rejects.toThrow(/no profile/);

  // signIn threw, but the credentials were accepted, so the user is signed
  // in and repairProfile can write the missing document
  await repairProfile(auth, db, PATIENT);

  const repaired = await getProfile(db, uid);
  expect(repaired).not.toBeNull();
  expect(repaired.role).toBe('patient');
  expect(repaired.patient.caregiverIds).toEqual([]);
});

test('repair refuses when a profile already exists', async () => {
  await signUp(auth, db, PATIENT);
  await expect(repairProfile(auth, db, PATIENT)).rejects.toThrow(/already exists/);
});

// ------------------------------------------------- account deletion (dec27)
//
// The functions' deleteAccount, sweep and accountResume, against the auth,
// Firestore and Storage emulators. Above each test: what it should do,
// written before the first run. Below the expectation: what the run gave.

describe('account deletion finishes', () => {
  const BUCKET = process.env.ECG_BUCKET;
  const P = 'del_patient';
  const C = 'del_caregiver';
  const T0 = Date.UTC(2026, 11, 27, 9, 0);
  const MIN = 60 * 1000;
  let acc, fdb, bucket, logger;

  const failing = (code) => { const e = new Error('down'); e.code = code; return e; };
  const brokenStorage = { bucket: () => ({ deleteFiles: async () => { throw failing(503); } }) };
  const brokenAuth = { deleteUser: async () => { throw failing('auth/internal-error'); } };

  const exists = async (path) => (await fdb.doc(path).get()).exists;
  const authExists = (uid) => admin.auth().getUser(uid).then(() => true, (e) => {
    if (e.code === 'auth/user-not-found') return false;
    throw e;
  });
  const fileExists = async (name) => (await bucket.file(name).exists())[0];
  const audits = async (uid) => (await fdb.collection('auditLog').where('targetId', '==', uid).get()).size;
  const FILE = `patients/${P}/recordings/r1.ecg`;

  async function seed() {
    await admin.auth().createUser({ uid: P });
    await admin.auth().createUser({ uid: C });
    await fdb.doc(`users/${P}`).set({ role: 'patient', fullName: 'Test Patient', patient: { caregiverIds: [C] } });
    await fdb.doc(`users/${P}/hourly/2026122712`).set({ hrAvg: 70 });
    await fdb.doc(`users/${P}/events/e1`).set({ kind: 'pause' });
    await fdb.doc(`users/${C}`).set({ role: 'caregiver', fullName: 'Test Caregiver', caregiver: { patientIds: [P] } });
    await fdb.doc(`careLinks/${P}_${C}`).set({ patientId: P, caregiverId: C, status: 'active' });
    await fdb.doc('linkCodes/123456').set({ patientId: P });
    await fdb.doc(`linkAttempts/${P}`).set({ count: 1 });
    await fdb.doc(`medAlarms/${P}_aspirin`).set({ patientId: P, medKey: 'aspirin' });
    await fdb.doc(`medDoses/${P}_aspirin_20261227_0800`).set({ patientId: P, medKey: 'aspirin' });
    await bucket.file(FILE).save(Buffer.from('ecg'));
  }

  // all of the patient's data is gone, the link revoked on both sides
  async function expectDataGone() {
    for (const path of [`users/${P}`, `users/${P}/hourly/2026122712`, `users/${P}/events/e1`,
      'linkCodes/123456', `linkAttempts/${P}`, `medAlarms/${P}_aspirin`,
      `medDoses/${P}_aspirin_20261227_0800`]) {
      expect([path, await exists(path)]).toEqual([path, false]);
    }
    expect((await fdb.doc(`careLinks/${P}_${C}`).get()).data().status).toBe('revoked');
    expect((await fdb.doc(`users/${C}`).get()).data().caregiver.patientIds).toEqual([]);
  }

  beforeAll(() => {
    acc = require('../functions/src/accounts');
    fn = require('../functions/src/admin');
    fdb = fn.db;
    bucket = fn.storage.bucket(BUCKET);
    logger = require('../functions/node_modules/firebase-functions/lib/logger/index.js');
  });

  beforeEach(async () => {
    await fetch('http://127.0.0.1:8080/emulator/v1/projects/munji-dev/databases/(default)/documents',
      { method: 'DELETE' });
    await bucket.deleteFiles({ force: true }).catch(() => {});
    await seed();
  });

  afterEach(() => jest.restoreAllMocks());

  // D7: a normal deletion → all data and the sign-in account gone, the
  // file gone, the marker gone, one auditLog entry with the fixed id. The
  // caregiver's account stays.
  // Result: passed on the first run (27 Dec 2026).
  test('D7: a normal deletion removes everything, once', async () => {
    await acc.deleteAccount(P, { nowMs: T0, bucketName: BUCKET });
    await expectDataGone();
    expect(await fileExists(FILE)).toBe(false);
    expect(await authExists(P)).toBe(false);
    expect(await authExists(C)).toBe(true);
    expect(await exists(`accountDeletions/${P}`)).toBe(false);
    expect(await audits(P)).toBe(1);
    expect(await exists(`auditLog/account_deleted_${P}`)).toBe(true);
  });

  // D8: Storage fails. After the failure: the data is gone, the sign-in
  // account is still there, the marker says files / 503, and no auditLog
  // yet. A sweep 10 minutes later does nothing (too soon); 16 minutes later
  // it finishes: everything gone, marker gone, exactly one auditLog. The
  // logs hold no name, email or token.
  // Result: passed on the first run (27 Dec 2026).
  test('D8: Storage fails, then the sweep finishes it', async () => {
    const lines = [];
    for (const level of ['info', 'warn', 'error']) {
      jest.spyOn(logger, level).mockImplementation((msg, fields) => lines.push([msg, fields]));
    }
    const err = await acc.deleteAccount(P, { nowMs: T0, bucketName: BUCKET, storage: brokenStorage })
      .catch((e) => e);
    expect(err).toBeInstanceOf(Error);
    expect(err.step).toBe('files');
    await expectDataGone();
    expect(await fileExists(FILE)).toBe(true);
    expect(await authExists(P)).toBe(true);
    const m = (await fdb.doc(`accountDeletions/${P}`).get()).data();
    expect(m).toMatchObject({ attempts: 1, lastStep: 'files', lastCode: '503' });
    expect(m.requestedAt.toMillis()).toBe(T0);
    expect(await audits(P)).toBe(0);

    expect(await acc.sweepDeletions({ nowMs: T0 + 10 * MIN, bucketName: BUCKET }))
      .toEqual({ tried: 0, done: 0, failed: 0, stuck: 0 });
    expect(await acc.sweepDeletions({ nowMs: T0 + 16 * MIN, bucketName: BUCKET }))
      .toEqual({ tried: 1, done: 1, failed: 0, stuck: 0 });
    await expectDataGone();
    expect(await fileExists(FILE)).toBe(false);
    expect(await authExists(P)).toBe(false);
    expect(await exists(`accountDeletions/${P}`)).toBe(false);
    expect(await audits(P)).toBe(1);

    const allowed = ['uid', 'step', 'code', 'attempts', 'lastStep', 'lastCode', 'state',
      'tried', 'done', 'failed', 'stuck'];
    for (const [, fields] of lines) {
      for (const k of Object.keys(fields || {})) expect(allowed).toContain(k);
    }
    expect(JSON.stringify(lines)).not.toMatch(/Test Patient|Test Caregiver/);
  });

  // The sweep at 24 tries: one error line "stuck" with the uid, the step and
  // the code, and it still tries (and here finishes).
  // Result: passed on the first run (27 Dec 2026).
  test('a deletion stuck at 24 tries is logged, and still tried', async () => {
    await fdb.doc(`accountDeletions/${P}`).set({
      requestedAt: fn.Timestamp.fromMillis(T0), lastAttemptAt: fn.Timestamp.fromMillis(T0),
      attempts: 24, lastStep: 'files', lastCode: '503'
    });
    const error = jest.spyOn(logger, 'error').mockImplementation(() => {});
    expect(await acc.sweepDeletions({ nowMs: T0 + 61 * MIN, bucketName: BUCKET }))
      .toEqual({ tried: 1, done: 1, failed: 0, stuck: 1 });
    expect(error).toHaveBeenCalledWith('account delete stuck',
      { uid: P, attempts: 24, lastStep: 'files', lastCode: '503' });
    expect(await authExists(P)).toBe(false);
  });

  // D9: the sign-in deletion fails → the marker says auth, the account is
  // still there. Then accountResume as that user → {state: 'deleted'}, the
  // sign-in account and the marker gone, still one auditLog.
  // Result: passed on the first run (27 Dec 2026).
  test('D9: the sign-in deletion fails, then accountResume finishes it', async () => {
    const err = await acc.deleteAccount(P, { nowMs: T0, bucketName: BUCKET, auth: brokenAuth })
      .catch((e) => e);
    expect(err.step).toBe('auth');
    expect(await authExists(P)).toBe(true);
    expect((await fdb.doc(`accountDeletions/${P}`).get()).data())
      .toMatchObject({ lastStep: 'auth', lastCode: 'auth/internal-error' });
    expect(await audits(P)).toBe(1);

    expect(await acc.accountResume.run({ data: {}, auth: { uid: P, token: {} } }))
      .toEqual({ state: 'deleted' });
    expect(await authExists(P)).toBe(false);
    expect(await exists(`accountDeletions/${P}`)).toBe(false);
    expect(await audits(P)).toBe(1);
  });

  // D11: accountResume with no marker → {state: 'none'}, nothing changed:
  // the profile, its data, the file and the sign-in account all stay, and no
  // marker or auditLog appears. Without sign-in → unauthenticated.
  // Result: passed on the first run (27 Dec 2026).
  test('D11: accountResume without a marker changes nothing', async () => {
    expect(await acc.accountResume.run({ data: {}, auth: { uid: P, token: {} } }))
      .toEqual({ state: 'none' });
    expect(await exists(`users/${P}`)).toBe(true);
    expect(await exists(`medAlarms/${P}_aspirin`)).toBe(true);
    expect((await fdb.doc(`careLinks/${P}_${C}`).get()).data().status).toBe('active');
    expect(await fileExists(FILE)).toBe(true);
    expect(await authExists(P)).toBe(true);
    expect(await exists(`accountDeletions/${P}`)).toBe(false);
    expect(await audits(P)).toBe(0);

    const err = await acc.accountResume.run({ data: {} }).catch((e) => e);
    expect(err.code).toBe('unauthenticated');
  });

  // D12: deleteAccount twice in a row → the second succeeds too; nothing is
  // doubled: one auditLog, the caregiver's list stays empty, no marker.
  // Result: passed on the first run (27 Dec 2026).
  test('D12: deleting twice is safe', async () => {
    await acc.deleteAccount(P, { nowMs: T0, bucketName: BUCKET });
    await expect(acc.deleteAccount(P, { nowMs: T0 + MIN, bucketName: BUCKET })).resolves.toBeUndefined();
    await expectDataGone();
    expect(await authExists(P)).toBe(false);
    expect(await audits(P)).toBe(1);
    expect(await exists(`accountDeletions/${P}`)).toBe(false);
    expect((await fdb.collection('careLinks').get()).size).toBe(1);
  });
});
