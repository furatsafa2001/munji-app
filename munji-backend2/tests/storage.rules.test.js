/**
 * MUNJI — Cloud Storage rules tests
 *
 *   npm run test:rules     (starts the firestore + storage emulators)
 *
 * Storage rules read caregiverIds from Firestore, so both emulators run and
 * the patient documents are seeded first.
 */

const fs = require('fs');
const { initializeTestEnvironment, assertFails, assertSucceeds } =
  require('@firebase/rules-unit-testing');
const { doc, setDoc } = require('firebase/firestore');
const { ref, uploadBytes, getBytes, deleteObject } = require('firebase/storage');

const BUCKET = 'munji-dev.firebasestorage.app';
const SAFA = 'uid_patient_safa';
const NORA = 'uid_caregiver_nora';
const STRANGER = 'uid_stranger';

const PATH = `patients/${SAFA}/recordings/rec_test_0001.ecg`;
const BYTES = new Uint8Array(15032);
const META = { contentType: 'application/octet-stream', customMetadata: { kind: 'manual' } };

let env;

beforeAll(async () => {
  env = await initializeTestEnvironment({
    projectId: 'munji-dev',
    firestore: { rules: fs.readFileSync('firestore.rules', 'utf8'), host: '127.0.0.1', port: 8080 },
    storage: { rules: fs.readFileSync('storage.rules', 'utf8'), host: '127.0.0.1', port: 9199 }
  });
});

afterAll(async () => { if (env) await env.cleanup(); });

beforeEach(async () => {
  await env.clearFirestore();
  await env.clearStorage();
  await env.withSecurityRulesDisabled(async (ctx) => {
    await setDoc(doc(ctx.firestore(), 'users', SAFA), {
      role: 'patient', patient: { caregiverIds: [NORA] }
    });
    await uploadBytes(ref(ctx.storage(BUCKET), PATH), BYTES, META);
  });
});

const st = (uid) => env.authenticatedContext(uid).storage(BUCKET);
const newPath = (patient = SAFA) => `patients/${patient}/recordings/rec_new_0001.ecg`;

test('patient uploads a recording to their own folder', async () => {
  await assertSucceeds(uploadBytes(ref(st(SAFA), newPath()), BYTES, META));
});

test('patient cannot upload into another patient\'s folder', async () => {
  await assertFails(uploadBytes(ref(st(SAFA), newPath('uid_patient_ahmed')), BYTES, META));
});

test('caregiver cannot upload for the patient', async () => {
  await assertFails(uploadBytes(ref(st(NORA), newPath()), BYTES, META));
});

test('upload without kind metadata is rejected', async () => {
  await assertFails(uploadBytes(ref(st(SAFA), newPath()), BYTES,
    { contentType: 'application/octet-stream' }));
});

// ── alert strips (kind 'event') ──

const EVENT_ID = '0123456789abcdef0123456789abcdef';
const STRIP_PATH = `patients/${SAFA}/recordings/strip_test_0001.ecg`;
const STRIP = new Uint8Array(45032);                 // 60 s, format version 2
// clearStorage does not empty this bucket, so every strip upload goes to a
// name no earlier test used: a denial then comes from the rule under test,
// never from `resource == null`.
let stripN = 0;
const freshPath = (patient = SAFA) =>
  `patients/${patient}/recordings/strip_new_${String(++stripN).padStart(4, '0')}.ecg`;
const stripMeta = (extra = {}) => ({
  contentType: 'application/octet-stream',
  customMetadata: { kind: 'event', eventId: EVENT_ID, ...extra }
});

test('patient uploads a 60 s strip that names its alert', async () => {
  await assertSucceeds(uploadBytes(ref(st(SAFA), freshPath()), STRIP, stripMeta()));
});

test('R5: a strip without eventId is rejected', async () => {
  await assertFails(uploadBytes(ref(st(SAFA), freshPath()), STRIP,
    { contentType: 'application/octet-stream', customMetadata: { kind: 'event' } }));
});

test.each([
  ['too short', '0123456789abcdef'],
  ['upper case', '0123456789ABCDEF0123456789ABCDEF'],
  ['a UUID with dashes', '01234567-89ab-cdef-0123-456789abcdef'],
  ['not hex', 'zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz']
])('R5: a strip whose eventId is %s is rejected', async (_, eventId) => {
  await assertFails(uploadBytes(ref(st(SAFA), freshPath()), STRIP, stripMeta({ eventId })));
});

test('R5: a caregiver cannot upload a strip for the patient', async () => {
  await assertFails(uploadBytes(ref(st(NORA), freshPath()), STRIP, stripMeta()));
});

test('R5: a strip in another patient\'s folder is rejected', async () => {
  await assertFails(uploadBytes(ref(st(SAFA), freshPath('uid_patient_ahmed')), STRIP, stripMeta()));
});

test('R5: a strip over 45,032 bytes is rejected', async () => {
  await assertFails(uploadBytes(ref(st(SAFA), freshPath()), new Uint8Array(45033), stripMeta()));
});

test('a manual recording still has the 32 KB limit', async () => {
  await assertFails(uploadBytes(ref(st(SAFA), freshPath()), STRIP, META));
});

test('a strip cannot be overwritten', async () => {
  await env.withSecurityRulesDisabled(async (ctx) => {
    await uploadBytes(ref(ctx.storage(BUCKET), STRIP_PATH), STRIP, stripMeta());
  });
  await assertFails(uploadBytes(ref(st(SAFA), STRIP_PATH), STRIP, stripMeta()));
});

test('R6: patient and linked caregiver download a strip, stranger cannot', async () => {
  await env.withSecurityRulesDisabled(async (ctx) => {
    await uploadBytes(ref(ctx.storage(BUCKET), STRIP_PATH), STRIP, stripMeta());
  });
  await assertSucceeds(getBytes(ref(st(SAFA), STRIP_PATH)));
  await assertSucceeds(getBytes(ref(st(NORA), STRIP_PATH)));
  await assertFails(getBytes(ref(st(STRANGER), STRIP_PATH)));
});

test('oversized upload is rejected', async () => {
  await assertFails(uploadBytes(ref(st(SAFA), newPath()), new Uint8Array(40 * 1024), META));
});

test('wrong file name is rejected', async () => {
  await assertFails(uploadBytes(ref(st(SAFA), `patients/${SAFA}/recordings/x.json`), BYTES, META));
});

test('an existing recording cannot be overwritten', async () => {
  await assertFails(uploadBytes(ref(st(SAFA), PATH), BYTES, META));
});

test('patient and linked caregiver download, stranger cannot', async () => {
  await assertSucceeds(getBytes(ref(st(SAFA), PATH)));
  await assertSucceeds(getBytes(ref(st(NORA), PATH)));
  await assertFails(getBytes(ref(st(STRANGER), PATH)));
});

test('patient deletes their recording, caregiver cannot', async () => {
  await assertFails(deleteObject(ref(st(NORA), PATH)));
  await assertSucceeds(deleteObject(ref(st(SAFA), PATH)));
});

test('a revoked caregiver loses file access immediately', async () => {
  await env.withSecurityRulesDisabled(async (ctx) => {
    await setDoc(doc(ctx.firestore(), 'users', SAFA), { role: 'patient', patient: { caregiverIds: [] } });
  });
  await assertFails(getBytes(ref(st(NORA), PATH)));
});

test('anything outside patients/ is closed', async () => {
  await assertFails(uploadBytes(ref(st(SAFA), 'public/x.ecg'), BYTES, META));
});
