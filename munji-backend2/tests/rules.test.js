/**
 * MUNJI — security rules tests
 *
 *   firebase emulators:exec --only firestore "npm test"
 *
 * Every rule is tested twice: once for the case that must be allowed, once
 * for the case that must be denied. A rule with only a positive test proves
 * nothing — an open rule passes it too.
 */

const fs = require('fs');
const { initializeTestEnvironment, assertFails, assertSucceeds } =
  require('@firebase/rules-unit-testing');
const {
  doc, getDoc, getDocs, setDoc, updateDoc, deleteDoc, serverTimestamp, Timestamp,
  collection, query, where, runTransaction
} = require('firebase/firestore');
const { hourKey } = require('../functions/src/riyadh');

const SAFA = 'uid_patient_safa';
const AHMED = 'uid_patient_ahmed';
const NORA = 'uid_caregiver_nora';
const STRANGER = 'uid_stranger';

let env;
const PAIRED_AT = new Date('2026-10-01T08:00:00Z');

beforeAll(async () => {
  env = await initializeTestEnvironment({
    projectId: 'munji-dev',
    firestore: {
      rules: fs.readFileSync('firestore.rules', 'utf8'),
      // stated explicitly so the suite runs both ways: directly with
      // `npx jest` against an already-running emulator, and wrapped in
      // `firebase emulators:exec`, which starts its own
      host: '127.0.0.1',
      port: 8080
    }
  });
});

afterAll(async () => { if (env) await env.cleanup(); });

beforeEach(async () => {
  await env.clearFirestore();
  await env.withSecurityRulesDisabled(async (ctx) => {
    const db = ctx.firestore();
    await setDoc(doc(db, 'users', SAFA), {
      role: 'patient', fullName: 'Safa Khan', phone: '+966567290751',
      email: 'safa.khan@email.com', locale: 'ar', fcmTokens: [],
      createdAt: new Date(), disabled: false,
      patient: { caregiverIds: [NORA], emergencyNumber: '911' }
    });
    await setDoc(doc(db, 'users', AHMED), {
      role: 'patient', fullName: 'Ahmed Khan', phone: '+966551234500',
      email: 'ahmed.khan@email.com', locale: 'ar', fcmTokens: [],
      createdAt: new Date(), disabled: false,
      patient: { caregiverIds: [], emergencyNumber: '911' }
    });
    await setDoc(doc(db, 'users', NORA), {
      role: 'caregiver', fullName: 'Nora Khan', phone: '+966551234567',
      email: 'nora.khan@email.com', locale: 'ar', fcmTokens: [],
      createdAt: new Date(), disabled: false,
      caregiver: { patientIds: [SAFA] }
    });
    await setDoc(doc(db, 'users', SAFA, 'device', 'current'), {
      status: 'paired', serial: 'MUNJI-3C84270B4F2A', model: 'munji-v1', firmware: null,
      pairedAt: PAIRED_AT, connected: true, charging: null, worn: null,
      battery: 85, lastSeenAt: new Date()
    });
    await setDoc(doc(db, 'users', SAFA, 'recordings', 'rec_seed_0001'), {
      kind: 'manual', startedAt: new Date(), durationSec: 30, sampleRateHz: 250,
      uvPerLsb: 1.5258789, storagePath: `patients/${SAFA}/recordings/rec_seed_0001.ecg`,
      avgHr: 74, saved: false, createdAt: new Date()
    });
    await setDoc(doc(db, 'users', SAFA, 'daily', '20261009'), { dayKey: '20261009', hrAvg: 72 });
    await setDoc(doc(db, 'careLinks', `${SAFA}_${NORA}`), {
      patientId: SAFA, caregiverId: NORA, status: 'active', priority: 1
    });
    await setDoc(doc(db, 'careLinks', `${AHMED}_${NORA}`), {
      patientId: AHMED, caregiverId: NORA, status: 'active', priority: 1
    });
    await setDoc(doc(db, 'users', SAFA, 'events', 'evt1'), {
      type: 'afib', tier: 'crit', source: 'model', startedAt: new Date(), hrAtEvent: 132
    });
    await setDoc(doc(db, 'medAlarms', `${SAFA}_aspirin100mg`), {
      patientId: SAFA, medKey: 'aspirin100mg', medName: 'Aspirin 100 mg',
      dose: '1 tablet', timeLocal: '08:00', repeatDays: [0,1,2,3,4,5,6],
      enabled: true, createdBy: SAFA, createdByRole: 'patient'
    });
    await setDoc(doc(db, 'linkCodes', '123456'), {
      patientId: SAFA, used: false, attempts: 0
    });
    await setDoc(doc(db, 'auditLog', 'log1'), { actorId: SAFA, action: 'view_patient' });
  });
});

const as = (uid) => env.authenticatedContext(uid).firestore();
const anon = () => env.unauthenticatedContext().firestore();

// ------------------------------------------------------------------ users

test('patient reads own profile', async () => {
  await assertSucceeds(getDoc(doc(as(SAFA), 'users', SAFA)));
});

test('linked caregiver reads the patient profile', async () => {
  await assertSucceeds(getDoc(doc(as(NORA), 'users', SAFA)));
});

test('stranger cannot read a patient profile', async () => {
  await assertFails(getDoc(doc(as(STRANGER), 'users', SAFA)));
});

test('anonymous cannot read anything', async () => {
  await assertFails(getDoc(doc(anon(), 'users', SAFA)));
});

test('patient cannot add a caregiver to their own document', async () => {
  await assertFails(updateDoc(doc(as(SAFA), 'users', SAFA), {
    'patient.caregiverIds': [NORA, STRANGER]
  }));
});

test('patient cannot change their own role', async () => {
  await assertFails(updateDoc(doc(as(SAFA), 'users', SAFA), { role: 'caregiver' }));
});

test('patient can update their own phone number', async () => {
  await assertSucceeds(updateDoc(doc(as(SAFA), 'users', SAFA), { phone: '+966500000000' }));
});

test('patient marks their device as paired', async () => {
  await assertSucceeds(updateDoc(doc(as(SAFA), 'users', SAFA), { devicePaired: true }));
});

test('user cannot disable or re-enable their own account', async () => {
  await assertFails(updateDoc(doc(as(SAFA), 'users', SAFA), { disabled: true }));

  await env.withSecurityRulesDisabled(async (ctx) => {
    await updateDoc(doc(ctx.firestore(), 'users', SAFA), { disabled: true });
  });
  await assertFails(updateDoc(doc(as(SAFA), 'users', SAFA), { disabled: false }));
});

test('unknown top-level profile fields are rejected', async () => {
  await assertFails(updateDoc(doc(as(SAFA), 'users', SAFA), { isAdmin: true }));
});

// ----------------------------------------------------------------- events

test('linked caregiver reads events', async () => {
  await assertSucceeds(getDoc(doc(as(NORA), 'users', SAFA, 'events', 'evt1')));
});

test('unlinked user cannot read events', async () => {
  await assertFails(getDoc(doc(as(STRANGER), 'users', SAFA, 'events', 'evt1')));
});

test('patient cannot fabricate an event', async () => {
  await assertFails(setDoc(doc(as(SAFA), 'users', SAFA, 'events', 'evt_fake'), {
    type: 'vt', tier: 'crit', source: 'model', startedAt: new Date()
  }));
});

test('patient cannot suppress an event', async () => {
  await assertFails(deleteDoc(doc(as(SAFA), 'users', SAFA, 'events', 'evt1')));
});

// -------------------------------------------------------------- medAlarms

test('patient creates their own alarm', async () => {
  await assertSucceeds(setDoc(doc(as(SAFA), 'medAlarms', `${SAFA}_omega3`), {
    patientId: SAFA, medKey: 'omega3', medName: 'Omega-3', dose: '1 capsule',
    timeLocal: '21:00', repeatDays: [0, 1, 2, 3, 4, 5, 6],
    enabled: true, createdBy: SAFA, createdByRole: 'patient'
  }));
});

test('an alarm id that does not match the medicine key is rejected', async () => {
  // without this, the collision that prevents duplicates could be bypassed
  await assertFails(setDoc(doc(as(SAFA), 'medAlarms', 'anything_i_like'), {
    patientId: SAFA, medKey: 'omega3', medName: 'Omega-3', dose: '1 capsule',
    timeLocal: '21:00', repeatDays: [0], enabled: true,
    createdBy: SAFA, createdByRole: 'patient'
  }));
});

test('the medicine key cannot be changed after creation', async () => {
  await assertFails(updateDoc(doc(as(SAFA), 'medAlarms', `${SAFA}_aspirin100mg`), {
    medKey: 'somethingelse'
  }));
});

test('linked caregiver creates an alarm for the patient', async () => {
  await assertSucceeds(setDoc(doc(as(NORA), 'medAlarms', `${SAFA}_atorvastatin20mg`), {
    patientId: SAFA, medKey: 'atorvastatin20mg', medName: 'Atorvastatin 20 mg',
    dose: '1 tablet', timeLocal: '20:00', repeatDays: [0, 1, 2, 3, 4, 5, 6],
    enabled: true, createdBy: NORA, createdByRole: 'caregiver'
  }));
});

test('caregiver cannot duplicate a medicine the patient already added', async () => {
  // same medicine, different spelling, different person — same document id,
  // so the create collides instead of producing a second reminder
  await assertFails(setDoc(doc(as(NORA), 'medAlarms', `${SAFA}_aspirin100mg`), {
    patientId: SAFA, medKey: 'aspirin100mg', medName: 'aspirin 100mg',
    dose: '1 tablet', timeLocal: '09:00', repeatDays: [0], enabled: true,
    createdBy: NORA, createdByRole: 'caregiver'
  }));
});

test('linked caregiver can toggle an alarm the patient created', async () => {
  await assertSucceeds(updateDoc(doc(as(NORA), 'medAlarms', `${SAFA}_aspirin100mg`), { enabled: false }));
});

test('linked caregiver can delete an alarm', async () => {
  await assertSucceeds(deleteDoc(doc(as(NORA), 'medAlarms', `${SAFA}_aspirin100mg`)));
});

test('a revoked caregiver loses access immediately', async () => {
  // revocation removes the uid from caregiverIds; nothing else is needed
  await env.withSecurityRulesDisabled(async (ctx) => {
    await setDoc(doc(ctx.firestore(), 'users', SAFA), {
      role: 'patient', fullName: 'Safa Khan', phone: '+966567290751',
      email: 'safa.khan@email.com', locale: 'ar', fcmTokens: [],
      createdAt: new Date(), disabled: false,
      patient: { caregiverIds: [], emergencyNumber: '911' }
    });
  });
  await assertFails(getDoc(doc(as(NORA), 'users', SAFA)));
  await assertFails(getDoc(doc(as(NORA), 'users', SAFA, 'device', 'current')));
  await assertFails(getDoc(doc(as(NORA), 'users', SAFA, 'recordings', 'rec_seed_0001')));
  await assertFails(updateDoc(doc(as(NORA), 'medAlarms', `${SAFA}_aspirin100mg`), { enabled: false }));
});

test('caregiver cannot manage alarms for a patient they are not linked to', async () => {
  // Nora has a careLink to Ahmed, but Ahmed's caregiverIds is empty —
  // the denormalised list is what rules trust, and it is server-written
  await assertFails(setDoc(doc(as(NORA), 'medAlarms', `${AHMED}_aspirin100mg`), {
    patientId: AHMED, medKey: 'aspirin100mg', medName: 'Aspirin 100 mg',
    dose: '1 tablet', timeLocal: '08:00', repeatDays: [0], enabled: true,
    createdBy: NORA, createdByRole: 'caregiver'
  }));
});

test('stranger cannot create an alarm for a patient', async () => {
  await assertFails(setDoc(doc(as(STRANGER), 'medAlarms', 'alarm_x'), {
    patientId: SAFA, medName: 'X', dose: '1', timeLocal: '08:00',
    repeatDays: [0], enabled: true, createdBy: STRANGER, createdByRole: 'caregiver'
  }));
});

test('alarm cannot be reassigned to another patient', async () => {
  await assertFails(updateDoc(doc(as(SAFA), 'medAlarms', `${SAFA}_aspirin100mg`), { patientId: AHMED }));
});

// The app adds a medicine in a transaction: read the id, then create.
const addInTransaction = (uid, key) => {
  const db = as(uid);
  return runTransaction(db, async (tx) => {
    const ref = doc(db, 'medAlarms', `${SAFA}_${key}`);
    if ((await tx.get(ref)).exists()) return 'duplicate';
    tx.set(ref, {
      patientId: SAFA, medKey: key, medName: key, dose: '', timeLocal: '08:00',
      repeatDays: [0], enabled: true, createdBy: uid,
      createdByRole: uid === SAFA ? 'patient' : 'caregiver'
    });
    return 'created';
  });
};

test('patient and linked caregiver add a medicine in a transaction', async () => {
  expect(await assertSucceeds(addInTransaction(SAFA, 'omega3'))).toBe('created');
  expect(await assertSucceeds(addInTransaction(NORA, 'metformin500mg'))).toBe('created');
  expect(await assertSucceeds(addInTransaction(SAFA, 'omega3'))).toBe('duplicate');
  expect(await assertSucceeds(addInTransaction(NORA, 'omega3'))).toBe('duplicate');
});

test('stranger learns nothing about a patient\'s medicines, not even a missing one', async () => {
  await assertFails(getDoc(doc(as(STRANGER), 'medAlarms', `${SAFA}_aspirin100mg`)));
  await assertFails(getDoc(doc(as(STRANGER), 'medAlarms', `${SAFA}_nothere`)));
  await assertFails(getDoc(doc(anon(), 'medAlarms', `${SAFA}_nothere`)));
  await assertFails(addInTransaction(STRANGER, 'omega3'));
});

test('patient and linked caregiver list the medicines, stranger does not', async () => {
  const list = (uid) => getDocs(query(collection(as(uid), 'medAlarms'), where('patientId', '==', SAFA)));
  expect((await assertSucceeds(list(SAFA))).size).toBe(1);
  expect((await assertSucceeds(list(NORA))).size).toBe(1);
  await assertFails(list(STRANGER));
});

test('either side can change the time of a shared alarm', async () => {
  await assertSucceeds(updateDoc(doc(as(SAFA), 'medAlarms', `${SAFA}_aspirin100mg`), { timeLocal: '09:00' }));
  await assertSucceeds(updateDoc(doc(as(NORA), 'medAlarms', `${SAFA}_aspirin100mg`), { timeLocal: '10:00' }));
});

// ------------------------------------------------- linkCodes / auditLog

test('nobody can read link codes', async () => {
  await assertFails(getDoc(doc(as(NORA), 'linkCodes', '123456')));
  await assertFails(getDoc(doc(as(SAFA), 'linkCodes', '123456')));
});

test('nobody can read the audit log', async () => {
  await assertFails(getDoc(doc(as(SAFA), 'auditLog', 'log1')));
});

test('nobody can write to the audit log', async () => {
  await assertFails(setDoc(doc(as(SAFA), 'auditLog', 'log_fake'), { actorId: SAFA }));
});

// ------------------------------------------------- shape validation

test('profile with a malformed phone number is rejected', async () => {
  await assertFails(updateDoc(doc(as(SAFA), 'users', SAFA), { phone: '0567290751' }));
});

test('profile with an unsupported locale is rejected', async () => {
  await assertFails(updateDoc(doc(as(SAFA), 'users', SAFA), { locale: 'fr' }));
});

test('new account cannot be created pre-linked to a patient', async () => {
  await assertFails(setDoc(doc(as(STRANGER), 'users', STRANGER), {
    role: 'caregiver', fullName: 'Stranger', phone: '+966500000001',
    email: 's@x.com', locale: 'en', fcmTokens: [],
    createdAt: new Date(), disabled: false,
    caregiver: { patientIds: [SAFA] }
  }));
});

test('new account cannot be created already disabled', async () => {
  await assertFails(setDoc(doc(as(STRANGER), 'users', STRANGER), {
    role: 'caregiver', fullName: 'New Caregiver', phone: '+966500000002',
    email: 'new@x.com', locale: 'en', fcmTokens: [],
    createdAt: new Date(), disabled: true,
    caregiver: { patientIds: [] }
  }));
});

test('valid new account is accepted', async () => {
  await assertSucceeds(setDoc(doc(as(STRANGER), 'users', STRANGER), {
    role: 'caregiver', fullName: 'New Caregiver', phone: '+966500000002',
    email: 'new@x.com', locale: 'en', fcmTokens: [],
    createdAt: new Date(), disabled: false,
    caregiver: { patientIds: [] }
  }));
});

// --------------------------------------------------------- device/current

const deviceRef = (who) => doc(as(who), 'users', SAFA, 'device', 'current');

const deviceUpdate = (o = {}) => ({
  status: 'paired', serial: 'MUNJI-3C84270B4F2A', model: 'munji-v1', firmware: null,
  pairedAt: PAIRED_AT, connected: true, charging: false, worn: true,
  battery: 70, lastSeenAt: serverTimestamp(), ...o
});

test('patient updates their device status', async () => {
  await assertSucceeds(setDoc(deviceRef(SAFA), deviceUpdate()));
});

test('charging and worn may be null until the firmware reports them', async () => {
  await assertSucceeds(setDoc(deviceRef(SAFA), deviceUpdate({ charging: null, worn: null })));
});

test('battery outside 0-100 is rejected', async () => {
  await assertFails(setDoc(deviceRef(SAFA), deviceUpdate({ battery: 150 })));
});

test('lastSeenAt from the phone clock is rejected', async () => {
  await assertFails(setDoc(deviceRef(SAFA), deviceUpdate({ lastSeenAt: new Date() })));
});

test('unknown fields on the device are rejected', async () => {
  await assertFails(setDoc(deviceRef(SAFA), deviceUpdate({ spo2: 98 })));
});

test('latest heart rate and HRV are accepted', async () => {
  await assertSucceeds(setDoc(deviceRef(SAFA), deviceUpdate({ hr: 72.4, rmssd: 32.1 })));
});

test('heart rate and HRV may be null when there is no fresh reading', async () => {
  await assertSucceeds(setDoc(deviceRef(SAFA), deviceUpdate({ hr: null, rmssd: null })));
});

test('heart rate outside 20-300 is rejected', async () => {
  await assertFails(setDoc(deviceRef(SAFA), deviceUpdate({ hr: 15 })));
  await assertFails(setDoc(deviceRef(SAFA), deviceUpdate({ hr: 301 })));
});

test('HRV outside 0-1000 or not a number is rejected', async () => {
  await assertFails(setDoc(deviceRef(SAFA), deviceUpdate({ rmssd: -1 })));
  await assertFails(setDoc(deviceRef(SAFA), deviceUpdate({ rmssd: 1001 })));
  await assertFails(setDoc(deviceRef(SAFA), deviceUpdate({ rmssd: '32' })));
});

test('only the document id "current" is allowed', async () => {
  await assertFails(setDoc(doc(as(SAFA), 'users', SAFA, 'device', 'second'),
    deviceUpdate({ pairedAt: serverTimestamp() })));
});

test('pairing a different device resets pairedAt to now', async () => {
  await assertSucceeds(setDoc(deviceRef(SAFA),
    deviceUpdate({ serial: 'MUNJI-AABBCCDDEEFF', pairedAt: serverTimestamp() })));
});

test('pairing a different device cannot keep the old pairedAt', async () => {
  await assertFails(setDoc(deviceRef(SAFA), deviceUpdate({ serial: 'MUNJI-AABBCCDDEEFF' })));
});

test('patient cannot write another patient\'s device', async () => {
  await assertFails(setDoc(doc(as(SAFA), 'users', AHMED, 'device', 'current'),
    deviceUpdate({ pairedAt: serverTimestamp() })));
});

test('caregiver can read the device but not write it', async () => {
  await assertSucceeds(getDoc(deviceRef(NORA)));
  await assertFails(setDoc(deviceRef(NORA), deviceUpdate()));
});

test('stranger cannot read the device', async () => {
  await assertFails(getDoc(deviceRef(STRANGER)));
});

// ------------------------------------------------------------- recordings

const recRef = (who) => doc(as(who), 'users', SAFA, 'recordings', 'rec_seed_0001');

test('patient and linked caregiver read a recording', async () => {
  await assertSucceeds(getDoc(recRef(SAFA)));
  await assertSucceeds(getDoc(recRef(NORA)));
});

test('stranger cannot read a recording', async () => {
  await assertFails(getDoc(recRef(STRANGER)));
});

test('patient saves a recording', async () => {
  await assertSucceeds(updateDoc(recRef(SAFA), { saved: true }));
});

test('patient cannot change anything but saved', async () => {
  await assertFails(updateDoc(recRef(SAFA), { avgHr: 60 }));
  await assertFails(updateDoc(recRef(SAFA), { saved: true, durationSec: 60 }));
});

test('caregiver cannot save a recording', async () => {
  await assertFails(updateDoc(recRef(NORA), { saved: true }));
});

test('nobody creates or deletes a recording document from the client', async () => {
  await assertFails(setDoc(doc(as(SAFA), 'users', SAFA, 'recordings', 'rec_fake_0001'), {
    kind: 'manual', durationSec: 30, saved: true
  }));
  await assertFails(deleteDoc(recRef(SAFA)));
});

// ----------------------------------------------------------------- hourly

const HOUR_MS = 60 * 60 * 1000;
const lastHourStart = () => Math.floor(Date.now() / HOUR_MS) * HOUR_MS - HOUR_MS;

const hourDoc = (startMs, o = {}) => {
  const key = hourKey(startMs);
  return {
    key,
    data: {
      hourStart: Timestamp.fromMillis(startMs),
      dayKey: key.slice(0, 8),
      hrAvg: 72, hrMin: 58, hrMax: 96, hrvAvg: 41.5, qualityPct: null,
      monitoredMin: 50, leadOffMin: 5, chargingMin: 0, disconnectedMin: 5,
      expireAt: Timestamp.fromMillis(startMs + 90 * 24 * HOUR_MS),
      createdAt: serverTimestamp(),
      ...o
    }
  };
};

const hourRef = (who, key, patient = SAFA) => doc(as(who), 'users', patient, 'hourly', key);

test('patient uploads a finished hour', async () => {
  const h = hourDoc(lastHourStart());
  await assertSucceeds(setDoc(hourRef(SAFA, h.key), h.data));
});

test('the same hour cannot be uploaded twice', async () => {
  const h = hourDoc(lastHourStart());
  await assertSucceeds(setDoc(hourRef(SAFA, h.key), h.data));
  await assertFails(setDoc(hourRef(SAFA, h.key), h.data));
});

test('an hour that has not finished is rejected', async () => {
  const h = hourDoc(lastHourStart() + HOUR_MS);
  await assertFails(setDoc(hourRef(SAFA, h.key), h.data));
});

test('the id must be the Riyadh hour of hourStart', async () => {
  const h = hourDoc(lastHourStart());
  const utcKey = new Date(lastHourStart()).toISOString().slice(0, 13).replace(/[-T]/g, '');
  await assertFails(setDoc(hourRef(SAFA, utcKey), { ...h.data, dayKey: utcKey.slice(0, 8) }));
});

test('minutes cannot add up to more than 60', async () => {
  const h = hourDoc(lastHourStart(), { monitoredMin: 60, leadOffMin: 10 });
  await assertFails(setDoc(hourRef(SAFA, h.key), h.data));
});

test('heart rate outside 20-300 is rejected', async () => {
  const h = hourDoc(lastHourStart(), { hrMax: 400 });
  await assertFails(setDoc(hourRef(SAFA, h.key), h.data));
});

test('expireAt must be exactly 90 days after the hour', async () => {
  const h = hourDoc(lastHourStart(), { expireAt: Timestamp.fromMillis(Date.now() + 400 * 24 * HOUR_MS) });
  await assertFails(setDoc(hourRef(SAFA, h.key), h.data));
});

test('caregiver cannot upload an hour for the patient', async () => {
  const h = hourDoc(lastHourStart());
  await assertFails(setDoc(hourRef(NORA, h.key), h.data));
});

test('linked caregiver reads hours, stranger does not', async () => {
  const h = hourDoc(lastHourStart());
  await setDoc(hourRef(SAFA, h.key), h.data);
  await assertSucceeds(getDoc(hourRef(NORA, h.key)));
  await assertFails(getDoc(hourRef(STRANGER, h.key)));
});

// ------------------------------------------------------------------ daily

test('daily summary is readable and never client-written', async () => {
  await assertSucceeds(getDoc(doc(as(NORA), 'users', SAFA, 'daily', '20261009')));
  await assertFails(setDoc(doc(as(SAFA), 'users', SAFA, 'daily', '20261009'), { hrAvg: 60 }));
});

// ---------------------------------------------------- retired collections

test('the old top-level collections are closed', async () => {
  await assertFails(getDoc(doc(as(SAFA), 'devices', SAFA)));
  await assertFails(setDoc(doc(as(SAFA), 'recordings', 'x'), { patientId: SAFA }));
});

// ------------------------------------------------------------- careLinks

test('either party reads their care link', async () => {
  await assertSucceeds(getDoc(doc(as(SAFA), 'careLinks', `${SAFA}_${NORA}`)));
  await assertSucceeds(getDoc(doc(as(NORA), 'careLinks', `${SAFA}_${NORA}`)));
});

test('the app lists links with the queries it actually uses', async () => {
  // patient side: my caregivers
  await assertSucceeds(getDocs(query(collection(as(SAFA), 'careLinks'),
    where('patientId', '==', SAFA), where('status', '==', 'active'))));
  // caregiver side: my patients
  await assertSucceeds(getDocs(query(collection(as(NORA), 'careLinks'),
    where('caregiverId', '==', NORA), where('status', '==', 'active'))));
});

test('nobody can list someone else\'s links', async () => {
  await assertFails(getDocs(query(collection(as(STRANGER), 'careLinks'),
    where('patientId', '==', SAFA))));
  await assertFails(getDocs(collection(as(NORA), 'careLinks')));
});

test('the redemption counter is server only', async () => {
  await assertFails(getDoc(doc(as(NORA), 'linkAttempts', NORA)));
  await assertFails(setDoc(doc(as(NORA), 'linkAttempts', NORA), { count: 0, windowStart: 0 }));
});

test('nobody can create a care link from the client', async () => {
  await assertFails(setDoc(doc(as(STRANGER), 'careLinks', `${SAFA}_${STRANGER}`), {
    patientId: SAFA, caregiverId: STRANGER, status: 'active'
  }));
});

// ------------------------------------------------------------ aiReports
//
// Task R3. Expected (before the first run): the AI's report of a wear is
// read by the patient and a linked caregiver, refused to an unlinked user
// and to a signed-out one; no client creates, changes or deletes one, the
// patient included.
// Result: as expected, first run (25 Dec 2026).

const AI_SESSION = '0123456789abcdef0123456789abcdef';
const seedAiReport = () => env.withSecurityRulesDisabled(async (ctx) => {
  await setDoc(doc(ctx.firestore(), 'users', SAFA, 'aiReports', AI_SESSION), {
    sessionId: AI_SESSION, kind: 'periodic', atSec: 300, json: '{}', schemaVersion: 1
  });
});
const aiReportRef = (db) => doc(db, 'users', SAFA, 'aiReports', AI_SESSION);

test('R3: the patient and a linked caregiver read the wear report', async () => {
  await seedAiReport();
  await assertSucceeds(getDoc(aiReportRef(as(SAFA))));
  await assertSucceeds(getDoc(aiReportRef(as(NORA))));
});

test('R3: an unlinked user and a signed-out one cannot read it', async () => {
  await seedAiReport();
  await assertFails(getDoc(aiReportRef(as(STRANGER))));
  await assertFails(getDoc(aiReportRef(as(AHMED))));
  await assertFails(getDoc(aiReportRef(anon())));
});

test('R3: no client writes a wear report', async () => {
  await assertFails(setDoc(doc(as(SAFA), 'users', SAFA, 'aiReports', 'fedcba9876543210fedcba9876543210'), {
    sessionId: 'fedcba9876543210fedcba9876543210', kind: 'final', atSec: 1, json: '{}'
  }));
  await seedAiReport();
  await assertFails(updateDoc(aiReportRef(as(SAFA)), { kind: 'final' }));
  await assertFails(deleteDoc(aiReportRef(as(SAFA))));
  await assertFails(updateDoc(aiReportRef(as(NORA)), { kind: 'final' }));
});

// ----------------------------------------------- accountDeletions (dec27)
//
// D10. Expected (before the first run): the app can neither read nor write
// the deletion marker, not even the user's own.
// Result: passed on the first run (27 Dec 2026).

test('D10: the deletion marker is server only', async () => {
  await env.withSecurityRulesDisabled(async (ctx) => {
    await setDoc(doc(ctx.firestore(), 'accountDeletions', SAFA), { attempts: 1 });
  });
  await assertFails(getDoc(doc(as(SAFA), 'accountDeletions', SAFA)));
  await assertFails(setDoc(doc(as(SAFA), 'accountDeletions', SAFA), { attempts: 0 }));
  await assertFails(deleteDoc(doc(as(SAFA), 'accountDeletions', SAFA)));
  await assertFails(setDoc(doc(as(AHMED), 'accountDeletions', AHMED), { attempts: 1 }));
  await assertFails(getDocs(collection(as(SAFA), 'accountDeletions')));
});

// ------------------------------------------------------ medDoses (dec27)
//
// M9. Expected (before the first run): the patient and a linked caregiver
// record a dose (create, or add the taken fields to the server's record);
// an unlinked caregiver, another patient and a signed-out user cannot;
// nobody writes missedNotifiedAt; the taken fields never change once
// written; the id, the times and the writer must be right; no deletion.
// Result: passed on the first run (27 Dec 2026).

const DOSE_AT = Date.UTC(2026, 11, 27, 5, 0); // 08:00 in Riyadh
const DAY = 24 * 60 * 60 * 1000;
const DOSE_ID = `${SAFA}_aspirin100mg_20261227_0800`;
const doseRef = (db, id = DOSE_ID) => doc(db, 'medDoses', id);
const taken = (who, role, o = {}) => ({
  patientId: SAFA, medKey: 'aspirin100mg',
  scheduledAt: Timestamp.fromMillis(DOSE_AT),
  expireAt: Timestamp.fromMillis(DOSE_AT + 90 * DAY),
  takenAt: serverTimestamp(), takenBy: who, takenByRole: role, ...o
});
const serverDose = (o = {}) => env.withSecurityRulesDisabled(async (ctx) => {
  await setDoc(doseRef(ctx.firestore()), {
    patientId: SAFA, medKey: 'aspirin100mg',
    scheduledAt: Timestamp.fromMillis(DOSE_AT),
    expireAt: Timestamp.fromMillis(DOSE_AT + 90 * DAY), ...o
  });
});

test('M9: the patient and a linked caregiver record a dose', async () => {
  await assertSucceeds(setDoc(doseRef(as(SAFA)), taken(SAFA, 'patient')));
  await assertSucceeds(setDoc(doseRef(as(NORA), `${SAFA}_omega3_20261227_0800`),
    taken(NORA, 'caregiver', { medKey: 'omega3' })));
});

test('M9: the taken fields are added to the server\'s record of a missed dose', async () => {
  await serverDose({ missedNotifiedAt: Timestamp.fromMillis(DOSE_AT + 31 * 60 * 1000) });
  await assertSucceeds(updateDoc(doseRef(as(NORA)), {
    takenAt: serverTimestamp(), takenBy: NORA, takenByRole: 'caregiver'
  }));
});

test('M9: an unlinked caregiver, another patient, a signed-out user cannot', async () => {
  await assertFails(setDoc(doseRef(as(STRANGER)), taken(STRANGER, 'caregiver')));
  await assertFails(setDoc(doseRef(as(AHMED)), taken(AHMED, 'caregiver')));
  await assertFails(setDoc(doseRef(anon()), taken(SAFA, 'patient')));
  await serverDose();
  await assertFails(updateDoc(doseRef(as(STRANGER)), {
    takenAt: serverTimestamp(), takenBy: STRANGER, takenByRole: 'caregiver'
  }));
});

test('M9: nobody writes missedNotifiedAt', async () => {
  await assertFails(setDoc(doseRef(as(SAFA)), taken(SAFA, 'patient', { missedNotifiedAt: serverTimestamp() })));
  await serverDose();
  await assertFails(updateDoc(doseRef(as(SAFA)), { missedNotifiedAt: serverTimestamp() }));
  await assertFails(updateDoc(doseRef(as(SAFA)), {
    takenAt: serverTimestamp(), takenBy: SAFA, takenByRole: 'patient', missedNotifiedAt: serverTimestamp()
  }));
});

test('M9: takenAt does not change once it is set', async () => {
  await assertSucceeds(setDoc(doseRef(as(SAFA)), taken(SAFA, 'patient')));
  await assertFails(updateDoc(doseRef(as(SAFA)), { takenAt: serverTimestamp() }));
  await assertFails(updateDoc(doseRef(as(NORA)), {
    takenAt: serverTimestamp(), takenBy: NORA, takenByRole: 'caregiver'
  }));
  await assertFails(setDoc(doseRef(as(SAFA)), taken(SAFA, 'patient')));
  await assertFails(deleteDoc(doseRef(as(SAFA))));
});

test('M9: the writer and their role must be right', async () => {
  await assertFails(setDoc(doseRef(as(NORA)), taken(SAFA, 'patient')));      // someone else
  await assertFails(setDoc(doseRef(as(NORA)), taken(NORA, 'patient')));      // wrong role
  await assertFails(setDoc(doseRef(as(SAFA)), taken(SAFA, 'caregiver')));
  await assertFails(setDoc(doseRef(as(SAFA)), taken(SAFA, 'patient', {
    takenAt: Timestamp.fromMillis(DOSE_AT)                                    // not now
  })));
});

test('M9: the id, scheduledAt and expireAt must be right', async () => {
  // expireAt a day short of 90 days, or a second over
  await assertFails(setDoc(doseRef(as(SAFA)), taken(SAFA, 'patient', {
    expireAt: Timestamp.fromMillis(DOSE_AT + 89 * DAY)
  })));
  await assertFails(setDoc(doseRef(as(SAFA)), taken(SAFA, 'patient', {
    expireAt: Timestamp.fromMillis(DOSE_AT + 90 * DAY + 1000)
  })));
  // scheduledAt not a timestamp
  await assertFails(setDoc(doseRef(as(SAFA)), taken(SAFA, 'patient', {
    scheduledAt: '2026-12-27T05:00:00Z', expireAt: Timestamp.fromMillis(DOSE_AT + 90 * DAY)
  })));
  // patientId or medKey not the id's
  await assertFails(setDoc(doseRef(as(SAFA), `${AHMED}_aspirin100mg_20261227_0800`), taken(SAFA, 'patient')));
  await assertFails(setDoc(doseRef(as(SAFA), `${SAFA}_omega3_20261227_0800`), taken(SAFA, 'patient')));
  // an id that is not {patient}_{medKey}_{yyyyMMdd}_{HHmm}, an extra field
  await assertFails(setDoc(doseRef(as(SAFA), `${SAFA}_aspirin100mg_2026127_800`), taken(SAFA, 'patient')));
  await assertFails(setDoc(doseRef(as(SAFA)), taken(SAFA, 'patient', { medName: 'Aspirin' })));
});

test('M9: who reads the doses', async () => {
  await serverDose();
  await assertSucceeds(getDoc(doseRef(as(SAFA))));
  await assertSucceeds(getDoc(doseRef(as(NORA))));
  await assertSucceeds(getDocs(query(collection(as(NORA), 'medDoses'), where('patientId', '==', SAFA))));
  await assertSucceeds(getDoc(doseRef(as(SAFA), `${SAFA}_omega3_20261227_0800`))); // not there yet
  await assertFails(getDoc(doseRef(as(STRANGER))));
  await assertFails(getDoc(doseRef(as(STRANGER), `${SAFA}_omega3_20261227_0800`)));
  await assertFails(getDoc(doseRef(anon())));
  await assertFails(getDocs(query(collection(as(STRANGER), 'medDoses'), where('patientId', '==', SAFA))));
});

// ------------------------------------------------------ timeZone (dec27)
//
// M10. Expected (before the first run): a user writes their own timeZone;
// not someone else's; not 65 characters, not empty, not a number.
// Result: passed on the first run (27 Dec 2026).

test('M10: my own timeZone, someone else\'s, 65 characters', async () => {
  await assertSucceeds(updateDoc(doc(as(SAFA), 'users', SAFA), { timeZone: 'Asia/Riyadh' }));
  await assertSucceeds(updateDoc(doc(as(NORA), 'users', NORA), { timeZone: 'A'.repeat(64) }));
  await assertFails(updateDoc(doc(as(NORA), 'users', SAFA), { timeZone: 'Asia/Dubai' }));
  await assertFails(updateDoc(doc(as(SAFA), 'users', SAFA), { timeZone: 'A'.repeat(65) }));
  await assertFails(updateDoc(doc(as(SAFA), 'users', SAFA), { timeZone: '' }));
  await assertFails(updateDoc(doc(as(SAFA), 'users', SAFA), { timeZone: 3 }));
});
