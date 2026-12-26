/**
 * The pushes of an alert (task 10, part 3): FCM to every linked caregiver,
 * in each caregiver's language, with the patient's first name only and the
 * time of the alert in Riyadh. No medical or medicine advice in any text.
 *
 *   alert              the alert is out (sent the first time)
 *   resend             every 5 minutes while nobody took it
 *   patient_ok         the patient said they are fine
 *   ambulance_ask      a minute out: "did you call the ambulance?"
 *   ambulance_remind   two minutes out, nobody said 'yes': call 997. Push
 *                      until the SMS works.
 *   tech               a device notice (check_patch...)
 *
 * The texts are in alertPushTexts.json; the kinds' texts are the app's
 * caregiver texts (alert_strings.dart), a test in munji_app checks that.
 *
 * Linked = in the patient's caregiverIds, the list every rule reads. A
 * token FCM says is dead is taken off its owner's profile. Nothing here
 * throws: a push that fails is logged, and the alert goes on.
 *
 * Logs carry the alert's id, kind, notice and counts: never a token, a
 * name or an email.
 */

const logger = require('firebase-functions/logger');

const TEXTS = require('./alertPushTexts.json');
const { firstName } = require('./alerts');
const { OFFSET_MS, DAY_MS } = require('./riyadh');

const CHANNEL = 'munji_alerts';           // alert_notifier.dart
const MESSAGE_TYPE = 'munji_alert';       // what the app looks for in `data`
const DEAD_TOKEN = Object.freeze([
  'messaging/registration-token-not-registered',
  'messaging/invalid-argument'
]);
const NOTICES = Object.freeze(Object.keys(TEXTS.notices));
// The ones the SMS goes with, once it is on.
const WITH_SMS = Object.freeze(['alert', 'resend', 'ambulance_remind']);

// ── the SMS: off until the client's provider is set up ───────────────────

// The one place that changes when the SMS is built: no provider code and
// no secrets until then. sends.sms stays 0.
const SMS_ON = false;

async function sendSms(ctx, notice, patientId, eventId) { // eslint-disable-line no-unused-vars
  if (!SMS_ON) return { sent: false, reason: 'off' };
  throw new Error('sms-not-built');
}

// ── texts (pure) ─────────────────────────────────────────────────────────

const fill = (s, v) => s.replace(/\{(\w+)\}/g, (m, k) => (k in v ? v[k] : m));

/** "at 3:05 PM", "yesterday at ...", "on 24 Dec 2026 at ..." in Riyadh,
 * as SosStrings.when in the app. */
function whenText(atMs, nowMs, lang) {
  const w = TEXTS.when;
  const at = new Date(atMs + OFFSET_MS);
  const h24 = at.getUTCHours();
  const h = h24 % 12 === 0 ? 12 : h24 % 12;
  const time = `${h}:${String(at.getUTCMinutes()).padStart(2, '0')} ${(h24 < 12 ? w.am : w.pm)[lang]}`;
  const dayOf = (t) => Math.floor((t + OFFSET_MS) / DAY_MS);
  const days = dayOf(nowMs) - dayOf(atMs);
  if (days === 0) return fill(w.today[lang], { time });
  if (days === 1) return fill(w.yesterday[lang], { time });
  const date = `${at.getUTCDate()} ${w.months[lang][at.getUTCMonth()]} ${at.getUTCFullYear()}`;
  return fill(w.other[lang], { date, time });
}

/** {title, body} of one notice, for one caregiver's language. */
function pushText(notice, alert, patientFirstName, lang, nowMs) {
  const name = patientFirstName || TEXTS.patient[lang];
  const kindText = TEXTS.kinds[alert.kind] ? TEXTS.kinds[alert.kind][lang] : alert.kind;
  const atMs = alert.detectedAt && alert.detectedAt.toMillis ? alert.detectedAt.toMillis() : nowMs;
  const v = { name, kind: fill(kindText, { name }), when: whenText(atMs, nowMs, lang) };
  let t = TEXTS.notices[notice];
  if (t.emergent) t = alert.tier === 'emergent' ? t.emergent : t.urgent;
  const [title, body] = t[lang];
  return { title: fill(title, v), body: fill(body, v) };
}

const isHigh = (notice, alert) =>
  alert.tier !== 'tech' && !['patient_ok', 'tech'].includes(notice);

/** The FCM message, without its tokens. `data` values are strings. */
function pushMessage(notice, patientId, eventId, alert, text) {
  const high = isHigh(notice, alert);
  // An alert and its resends share a tag, so a resend takes the place of
  // the last one in the caregiver's notification list.
  const tag = notice === 'alert' || notice === 'resend' ? eventId : `${eventId}-${notice}`;
  return {
    notification: { title: text.title, body: text.body },
    data: {
      type: MESSAGE_TYPE,
      notice,
      patientId,
      eventId,
      kind: String(alert.kind || ''),
      tier: String(alert.tier || '')
    },
    android: {
      priority: high ? 'high' : 'normal',
      notification: {
        channelId: CHANNEL,
        priority: high ? 'max' : 'default',
        visibility: 'public',
        sound: 'default',
        tag
      }
    },
    apns: {
      headers: { 'apns-priority': high ? '10' : '5' },
      payload: { aps: { sound: 'default' } }
    }
  };
}

/** The tokens FCM says are dead. If every one failed with invalid-argument,
 * the message is what is wrong, not the tokens: none is taken. */
function deadTokens(tokens, responses) {
  const codes = responses.map((r) => (r.success ? null : r.error && r.error.code));
  const allInvalid = codes.length > 0 && codes.every((c) => c === 'messaging/invalid-argument');
  if (allInvalid) return { dead: [], messageRefused: true };
  return { dead: tokens.filter((t, i) => DEAD_TOKEN.includes(codes[i])), messageRefused: false };
}

// ── sending ──────────────────────────────────────────────────────────────

/**
 * Sends `notice` about users/{patientId}/events/{eventId} to each linked
 * caregiver. ctx = {db, FieldValue, messaging, now?}. Returns what went
 * out, for the tests; never throws.
 */
async function notify(ctx, notice, patientId, eventId) {
  const report = { notice, caregivers: 0, sent: 0, failed: 0, removed: 0 };
  try {
    if (!NOTICES.includes(notice)) throw new Error('bad-notice');
    const nowMs = ctx.now ? ctx.now() : Date.now();
    const [patientSnap, alertSnap] = await Promise.all([
      ctx.db.doc(`users/${patientId}`).get(),
      ctx.db.doc(`users/${patientId}/events/${eventId}`).get()
    ]);
    const alert = alertSnap.data();
    const patient = patientSnap.data();
    if (!alert || !patient) {
      logger.info('alert push', { eventId, notice, code: 'no-alert' });
      return report;
    }
    const ids = (patient.patient && patient.patient.caregiverIds) || [];
    const patientFirst = firstName(patient);

    for (const cid of ids) {
      try {
        const cSnap = await ctx.db.doc(`users/${cid}`).get();
        const c = cSnap.data();
        if (!c) continue;
        report.caregivers += 1;
        const tokens = Array.isArray(c.fcmTokens)
          ? [...new Set(c.fcmTokens.filter((t) => typeof t === 'string' && t))]
          : [];
        if (!tokens.length) {
          logger.info('alert push', { eventId, kind: alert.kind, notice, code: 'no-tokens' });
          continue;
        }
        const lang = c.locale === 'en' ? 'en' : 'ar';
        const message = pushMessage(notice, patientId, eventId, alert,
          pushText(notice, alert, patientFirst, lang, nowMs));
        const res = await ctx.messaging.sendEachForMulticast({ ...message, tokens });
        report.sent += res.successCount;
        report.failed += res.failureCount;
        const { dead, messageRefused } = deadTokens(tokens, res.responses);
        if (messageRefused) logger.warn('alert push', { eventId, notice, code: 'message-refused' });
        if (dead.length) {
          await cSnap.ref.update({ fcmTokens: ctx.FieldValue.arrayRemove(...dead) });
          report.removed += dead.length;
        }
      } catch (e) {
        logger.warn('alert push', { eventId, notice, code: (e && e.code) || 'error' });
      }
    }
    if (WITH_SMS.includes(notice)) await sendSms(ctx, notice, patientId, eventId);
    logger.info('alert push', { eventId, kind: alert.kind, notice, ...report });
  } catch (e) {
    logger.warn('alert push', { eventId, notice, code: (e && e.code) || (e && e.message === 'bad-notice' ? 'bad-notice' : 'error') });
  }
  return report;
}

module.exports = {
  CHANNEL,
  MESSAGE_TYPE,
  DEAD_TOKEN,
  SMS_ON,
  TEXTS,
  sendSms,
  whenText,
  pushText,
  pushMessage,
  deadTokens,
  notify
};
