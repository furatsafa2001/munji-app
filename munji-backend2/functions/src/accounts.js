const { onCall, HttpsError } = require('firebase-functions/v2/https');
const { onSchedule } = require('firebase-functions/v2/scheduler');
const logger = require('firebase-functions/logger');

const { admin, db, storage, FieldValue, Timestamp, ECG_BUCKET } = require('./admin');

// Logs carry the uid, the step and the error code only.

/** How recent the caller's sign-in must be. The app asks for the password
 *  again just before deleting, so a phone left unlocked cannot do it. */
const RECENT_LOGIN_SECONDS = 5 * 60;

/** The sweep finishes a deletion whose last try is older than this, so it
 *  never runs alongside a try that is still going. */
const SWEEP_AFTER_MS = 15 * 60 * 1000;

/** After this many tries a deletion is logged as stuck, every hour, and is
 *  still tried. */
const STUCK_AFTER = 24;

/** The steps, in order: the data first, the sign-in account last, so the
 *  user can always come back and finish it. */
const STEPS = Object.freeze(['links', 'codes', 'profile', 'files', 'audit', 'auth']);

/** accountDeletions/{uid}: written before anything is deleted, removed after
 *  the sign-in account is gone. Server only (the deny-all rule). */
const markerRef = (uid) => db.doc(`accountDeletions/${uid}`);

/** One fixed id per user, so a retry never writes a second entry. */
const auditId = (uid) => `account_deleted_${uid}`;

const codeOf = (err) => (err && err.code != null ? String(err.code) : 'error');

// Firestore's ALREADY_EXISTS (gRPC 6).
const alreadyExists = (err) => err && (err.code === 6 || err.code === 'already-exists');

/** Deletes refs in batches of 400 (a batch takes 500 at most). */
async function deleteRefs(refs) {
  for (let i = 0; i < refs.length; i += 400) {
    const batch = db.batch();
    refs.slice(i, i + 400).forEach((r) => batch.delete(r));
    await batch.commit();
  }
}

/** Each step skips what is already gone, so all of them may run again. */
function steps(uid, now, { bucketName, storage: store, auth }) {
  return {
    // End every active link, on both sides. The other person's document is
    // updated only if it exists: writing to a missing one would create a
    // half-empty profile.
    async links() {
      const [asPatient, asCaregiver] = await Promise.all([
        db.collection('careLinks').where('patientId', '==', uid).where('status', '==', 'active').get(),
        db.collection('careLinks').where('caregiverId', '==', uid).where('status', '==', 'active').get()
      ]);
      for (const d of [...asPatient.docs, ...asCaregiver.docs]) {
        const { patientId, caregiverId } = d.data();
        const otherId = patientId === uid ? caregiverId : patientId;
        const otherRef = db.doc(`users/${otherId}`);
        await db.runTransaction(async (tx) => {
          const other = await tx.get(otherRef);
          tx.update(d.ref, { status: 'revoked', revokedAt: now, revokedBy: uid });
          if (other.exists) {
            tx.update(otherRef, patientId === uid
              ? { 'caregiver.patientIds': FieldValue.arrayRemove(uid) }
              : { 'patient.caregiverIds': FieldValue.arrayRemove(uid) });
          }
        });
      }
    },

    // Codes, rate-limit state, medicines and dose records of this user.
    async codes() {
      const found = await Promise.all(['linkCodes', 'medAlarms', 'medDoses'].map(
        (c) => db.collection(c).where('patientId', '==', uid).select().get()));
      await deleteRefs([...found.flatMap((s) => s.docs.map((d) => d.ref)), db.doc(`linkAttempts/${uid}`)]);
    },

    // The profile and all its subcollections (device, hourly, daily,
    // recordings, events, aiReports).
    async profile() {
      await db.recursiveDelete(db.doc(`users/${uid}`));
    },

    // ECG files. None there is not an error.
    async files() {
      if (!bucketName) return;
      await store.bucket(bucketName).deleteFiles({ prefix: `patients/${uid}/` });
    },

    // A record that it happened, without any personal data. Once.
    async audit() {
      try {
        await db.doc(`auditLog/${auditId(uid)}`).create({
          actorId: uid,
          action: 'account_deleted',
          targetType: 'users',
          targetId: uid,
          at: now
        });
      } catch (err) {
        if (!alreadyExists(err)) throw err;
      }
    },

    // Last: the sign-in account itself. Already gone counts as done.
    async auth() {
      try {
        await auth.deleteUser(uid);
      } catch (err) {
        if (err.code !== 'auth/user-not-found') throw err;
      }
    }
  };
}

/**
 * Removes one user and everything that is theirs. Writes the marker first;
 * on a failure the marker keeps the step and the error code, and the error
 * is thrown as before. The marker goes once the sign-in account is gone.
 *
 * `storage` and `auth` are for the tests (a Storage or sign-in that fails);
 * the app's functions use the real ones.
 */
async function deleteAccount(uid, {
  nowMs = Date.now(), bucketName, storage: store = storage, auth = admin.auth()
} = {}) {
  const now = Timestamp.fromMillis(nowMs);
  const marker = markerRef(uid);
  await db.runTransaction(async (tx) => {
    const m = await tx.get(marker);
    tx.set(marker, {
      ...(m.exists ? {} : { requestedAt: now }),
      attempts: FieldValue.increment(1),
      lastAttemptAt: now,
      lastStep: null,
      lastCode: null
    }, { merge: true });
  });

  const run = steps(uid, now, { bucketName, storage: store, auth });
  for (const step of STEPS) {
    try {
      await run[step]();
    } catch (err) {
      const code = codeOf(err);
      await marker.set({ lastStep: step, lastCode: code }, { merge: true })
        .catch(() => {}); // the error that matters is the step's
      err.step = step;
      throw err;
    }
  }
  await marker.delete();
}

/**
 * Finishes every deletion that stopped half way: its last try more than 15
 * minutes ago. Returns what it did, for the tests.
 */
async function sweepDeletions({ nowMs = Date.now(), ...opts } = {}) {
  const report = { tried: 0, done: 0, failed: 0, stuck: 0 };
  const cutoff = Timestamp.fromMillis(nowMs - SWEEP_AFTER_MS);
  const snap = await db.collection('accountDeletions').where('lastAttemptAt', '<=', cutoff).get();
  for (const d of snap.docs) {
    const uid = d.id;
    const m = d.data();
    report.tried += 1;
    if ((m.attempts || 0) >= STUCK_AFTER) {
      report.stuck += 1;
      logger.error('account delete stuck', {
        uid, attempts: m.attempts, lastStep: m.lastStep || null, lastCode: m.lastCode || null
      });
    }
    try {
      await deleteAccount(uid, { nowMs, ...opts });
      report.done += 1;
      logger.info('account delete finished', { uid });
    } catch (err) {
      report.failed += 1;
      logger.warn('account delete retry failed', { uid, step: err.step || null, code: codeOf(err) });
    }
  }
  return report;
}

/** With a marker: finishes the deletion → 'deleted'. Without: 'none', and
 *  nothing is changed. */
async function resumeAccount(uid, opts = {}) {
  const m = await markerRef(uid).get();
  if (!m.exists) return { state: 'none' };
  await deleteAccount(uid, opts);
  return { state: 'deleted' };
}

const accountDelete = onCall(async (request) => {
  const uid = request.auth && request.auth.uid;
  if (!uid) throw new HttpsError('unauthenticated', 'sign-in');

  const authTime = request.auth.token && request.auth.token.auth_time;
  if (!authTime || Date.now() / 1000 - authTime > RECENT_LOGIN_SECONDS) {
    throw new HttpsError('failed-precondition', 'recent-login');
  }

  try {
    await deleteAccount(uid, { bucketName: ECG_BUCKET.value() });
  } catch (err) {
    logger.error('account delete failed', { uid, step: err.step || null, code: codeOf(err) });
    throw new HttpsError('internal', 'delete-failed');
  }
  logger.info('account deleted', { uid });
  return { ok: true };
});

/**
 * The app asks this when it finds a signed-in account without a profile.
 * No recent sign-in needed: a marker exists only because this user already
 * asked for the deletion with their password.
 */
const accountResume = onCall(async (request) => {
  const uid = request.auth && request.auth.uid;
  if (!uid) throw new HttpsError('unauthenticated', 'sign-in');
  try {
    const out = await resumeAccount(uid, { bucketName: ECG_BUCKET.value() });
    logger.info('account resume', { uid, state: out.state });
    return out;
  } catch (err) {
    logger.error('account resume failed', { uid, step: err.step || null, code: codeOf(err) });
    throw new HttpsError('internal', 'delete-failed');
  }
});

/** Every hour: finishes the deletions that stopped half way. */
const accountDeletionSweep = onSchedule(
  { schedule: 'every 1 hours', timeZone: 'Asia/Riyadh' },
  async () => {
    const report = await sweepDeletions({ bucketName: ECG_BUCKET.value() });
    if (report.tried) logger.info('account delete sweep', report);
  }
);

module.exports = {
  accountDelete,
  accountResume,
  accountDeletionSweep,
  deleteAccount,
  sweepDeletions,
  resumeAccount,
  auditId,
  RECENT_LOGIN_SECONDS,
  SWEEP_AFTER_MS,
  STUCK_AFTER,
  STEPS
};
