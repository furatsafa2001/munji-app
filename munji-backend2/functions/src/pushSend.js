/**
 * One push to every linked caregiver of a patient: their tokens, FCM, and
 * taking off the tokens FCM says are dead. Shared by the alerts' pushes
 * (alertPush.js) and the missed doses' (medPush.js); each makes its own
 * message and its own log lines.
 *
 * Linked = in the patient's caregiverIds, the list every rule reads.
 */

const DEAD_TOKEN = Object.freeze([
  'messaging/registration-token-not-registered',
  'messaging/invalid-argument'
]);

/** The tokens FCM says are dead. If every one failed with invalid-argument,
 * the message is what is wrong, not the tokens: none is taken. */
function deadTokens(tokens, responses) {
  const codes = responses.map((r) => (r.success ? null : r.error && r.error.code));
  const allInvalid = codes.length > 0 && codes.every((c) => c === 'messaging/invalid-argument');
  if (allInvalid) return { dead: [], messageRefused: true };
  return { dead: tokens.filter((t, i) => DEAD_TOKEN.includes(codes[i])), messageRefused: false };
}

const tokensOf = (user) => (Array.isArray(user.fcmTokens)
  ? [...new Set(user.fcmTokens.filter((t) => typeof t === 'string' && t))]
  : []);

/**
 * Sends makeMessage(lang) to each linked caregiver of `patient` (the
 * patient's user document). ctx = {db, FieldValue, messaging}.
 *
 * log(level, code) is told 'no-tokens' (info), 'message-refused' (warn) and
 * a caregiver's error code (warn); the caller writes the line. Never throws
 * for one caregiver. Returns {caregivers, sent, failed, removed}.
 */
async function sendToCaregivers(ctx, patient, makeMessage, log) {
  const report = { caregivers: 0, sent: 0, failed: 0, removed: 0 };
  const ids = (patient.patient && patient.patient.caregiverIds) || [];
  for (const cid of ids) {
    try {
      const cSnap = await ctx.db.doc(`users/${cid}`).get();
      const c = cSnap.data();
      if (!c) continue;
      report.caregivers += 1;
      const tokens = tokensOf(c);
      if (!tokens.length) {
        log('info', 'no-tokens');
        continue;
      }
      const lang = c.locale === 'en' ? 'en' : 'ar';
      const res = await ctx.messaging.sendEachForMulticast({ ...makeMessage(lang), tokens });
      report.sent += res.successCount;
      report.failed += res.failureCount;
      const { dead, messageRefused } = deadTokens(tokens, res.responses);
      if (messageRefused) log('warn', 'message-refused');
      if (dead.length) {
        await cSnap.ref.update({ fcmTokens: ctx.FieldValue.arrayRemove(...dead) });
        report.removed += dead.length;
      }
    } catch (e) {
      log('warn', (e && e.code) || 'error');
    }
  }
  return report;
}

module.exports = { DEAD_TOKEN, deadTokens, sendToCaregivers };
