/**
 * The push of a missed dose (dec27, part 3): FCM to every linked caregiver,
 * in each caregiver's language, with the patient's first name only and the
 * dose's time on the patient's clock. Never the medicine's name: a lock
 * screen is not the place for what someone takes.
 *
 * The tokens and the dead ones are pushSend.js's, as for the alerts.
 * Logs carry the patient's uid, a short hash of the dose's id (the id holds
 * the medicine's key) and counts: never a token, a name or an email.
 */

const crypto = require('crypto');
const logger = require('firebase-functions/logger');

const { firstName } = require('./alerts');
const { CHANNEL, TEXTS: ALERT_TEXTS, whenText } = require('./alertPush');
const { sendToCaregivers } = require('./pushSend');

const MESSAGE_TYPE = 'munji_med';     // alert_push.dart looks for it in `data`
const NOTICE = 'med_missed';

const TEXTS = Object.freeze({
  ar: ['جرعة دواء فاتت: {name}', 'موعدها {when}، وما انسجلت.'],
  en: ['Missed dose: {name}', 'Due {when}, not marked as taken.']
});

const fill = (s, v) => s.replace(/\{(\w+)\}/g, (m, k) => (k in v ? v[k] : m));

/** For the logs: the dose's id holds the medicine's key, so not the id. */
const doseRef = (doseId) => crypto.createHash('sha256').update(doseId).digest('hex').slice(0, 12);

/** {title, body} for one caregiver's language. */
function medText(patientFirstName, scheduledMs, nowMs, zone, lang) {
  const v = {
    name: patientFirstName || ALERT_TEXTS.patient[lang],
    when: whenText(scheduledMs, nowMs, lang, zone)
  };
  const [title, body] = TEXTS[lang];
  return { title: fill(title, v), body: fill(body, v) };
}

/** The FCM message, without its tokens. Normal priority, on the alerts'
 * channel; no medicine, no dose id in `data`. */
function medMessage(patientId, ref, text) {
  return {
    notification: { title: text.title, body: text.body },
    data: { type: MESSAGE_TYPE, notice: NOTICE, patientId },
    android: {
      priority: 'normal',
      notification: { channelId: CHANNEL, priority: 'default', sound: 'default', tag: `med-${ref}` }
    },
    apns: {
      headers: { 'apns-priority': '5' },
      payload: { aps: { sound: 'default' } }
    }
  };
}

/**
 * Tells the linked caregivers of `patient` (the user document) that a dose
 * was missed. ctx = {db, FieldValue, messaging}. Never throws.
 */
async function notifyMissed(ctx, patientId, patient, dose, zone, nowMs) {
  const ref = doseRef(dose.doseId);
  const report = { caregivers: 0, sent: 0, failed: 0, removed: 0 };
  try {
    const first = firstName(patient);
    Object.assign(report, await sendToCaregivers(ctx, patient,
      (lang) => medMessage(patientId, ref, medText(first, dose.scheduledMs, nowMs, zone, lang)),
      (level, code) => logger[level]('med push', { patientId, doseRef: ref, code })));
    logger.info('med push', { patientId, doseRef: ref, ...report });
  } catch (e) {
    logger.warn('med push', { patientId, doseRef: ref, code: (e && e.code) || 'error' });
  }
  return report;
}

module.exports = { MESSAGE_TYPE, NOTICE, TEXTS, doseRef, medText, medMessage, notifyMissed };
