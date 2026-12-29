/**
 * Every 5 minutes: a dose not marked as taken 30 minutes after its time →
 * one push to the patient's linked caregivers (dec27, part 3).
 *
 * For each switched-on medicine (medAlarms, enabled), the doses medTime.js
 * says are missed now, on the patient's own clock (users/{uid}.timeZone;
 * Riyadh when there is none). In a transaction on medDoses/{doseId}: taken
 * or already told → nothing; otherwise missedNotifiedAt is written, and only
 * after that commits the push goes. So a dose is told once at most, even
 * when two runs overlap; a push that fails is not tried again.
 *
 * Known limit: it reads every switched-on medicine every 5 minutes. Fine
 * for the pilot; at scale, keep the next due time on each medicine instead.
 */

const { onSchedule } = require('firebase-functions/v2/scheduler');
const logger = require('firebase-functions/logger');

const { admin, db, FieldValue, Timestamp } = require('./admin');
const { DEFAULT_ZONE, validZone, dueDoses, expireAtMs } = require('./medTime');
const { notifyMissed, doseRef } = require('./medPush');

/** The patient's document and clock, read once per run. */
async function patientOf(ctx, patientId, cache) {
  if (!cache.has(patientId)) {
    const snap = await ctx.db.doc(`users/${patientId}`).get();
    const user = snap.data() || null;
    let zone = user && user.timeZone;
    if (!validZone(zone)) {
      logger.info('med missed', { patientId, code: zone ? 'bad-timezone' : 'no-timezone' });
      zone = DEFAULT_ZONE;
    }
    cache.set(patientId, { user, zone });
  }
  return cache.get(patientId);
}

/** One run. ctx = {db, FieldValue, Timestamp, messaging}. Returns counts,
 * for the tests and the log. */
async function checkMissed(ctx, nowMs) {
  const report = { medicines: 0, due: 0, told: 0, skipped: 0, failed: 0 };
  const cache = new Map();
  const alarms = await ctx.db.collection('medAlarms').where('enabled', '==', true).get();
  for (const doc of alarms.docs) {
    const alarm = doc.data();
    report.medicines += 1;
    if (typeof alarm.patientId !== 'string' || !alarm.patientId) continue;
    const { user, zone } = await patientOf(ctx, alarm.patientId, cache);
    if (!user) continue; // the account is being deleted
    for (const dose of dueDoses(alarm, zone, nowMs)) {
      report.due += 1;
      try {
        const ref = ctx.db.doc(`medDoses/${dose.doseId}`);
        const tell = await ctx.db.runTransaction(async (tx) => {
          const snap = await tx.get(ref);
          const d = snap.exists ? snap.data() : null;
          if (d && (d.takenAt || d.missedNotifiedAt)) return false;
          const at = ctx.Timestamp.fromMillis(nowMs);
          tx.set(ref, d ? { missedNotifiedAt: at } : {
            patientId: alarm.patientId,
            medKey: alarm.medKey,
            scheduledAt: ctx.Timestamp.fromMillis(dose.scheduledMs),
            expireAt: ctx.Timestamp.fromMillis(expireAtMs(dose.scheduledMs)),
            missedNotifiedAt: at
          }, { merge: true });
          return true;
        });
        if (!tell) {
          report.skipped += 1;
          continue;
        }
        report.told += 1;
        await notifyMissed(ctx, alarm.patientId, user, dose, zone, nowMs);
      } catch (e) {
        report.failed += 1;
        logger.warn('med missed', {
          patientId: alarm.patientId, doseRef: doseRef(dose.doseId), code: (e && e.code) || 'error'
        });
      }
    }
  }
  return report;
}

const medMissedCheck = onSchedule(
  { schedule: 'every 5 minutes', timeZone: 'Asia/Riyadh' },
  async () => {
    const report = await checkMissed({ db, FieldValue, Timestamp, messaging: admin.messaging() }, Date.now());
    if (report.due) logger.info('med missed check', report);
  }
);

module.exports = { checkMissed, medMissedCheck };
