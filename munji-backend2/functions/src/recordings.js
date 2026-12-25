const { onObjectFinalized, onObjectDeleted } = require('firebase-functions/v2/storage');
const { onSchedule } = require('firebase-functions/v2/scheduler');
const logger = require('firebase-functions/logger');

const { db, storage, Timestamp, FieldValue, ECG_BUCKET } = require('./admin');
const { validateRecording, RETENTION_DAYS } = require('./ecgFormat');
const { dayKey, DAY_MS } = require('./riyadh');
const { refreshRecordingsCount, DAILY_RETENTION_MS } = require('./summaries');

const PATH = /^patients\/([^/]+)\/recordings\/([A-Za-z0-9_-]{8,64})\.ecg$/;
const ALREADY_EXISTS = 6;

// The id the phone makes for an alert (alert contract, decision 6).
const EVENT_ID = /^[0-9a-f]{32}$/;
// An alert's code, AiAlertOut's: 'VF/VT', 'AF/AFL', 'WCT', 'NSVT'...
const ALERT_KIND = /^[A-Za-z0-9_-]+(\/[A-Za-z0-9_-]+)?$/;
const STRIP_TIERS = Object.freeze(['emergent', 'urgent']);
// The wear an example strip belongs to: the phone's session id (task R3).
const SESSION_ID = /^[0-9a-f]{32}$/;
// The kinds the decision layer asks an example strip for
// (decision_layer.dart, DecisionLayer._example). storage.rules has the same.
const EXAMPLE_KINDS = Object.freeze(['PAC', 'PVC', 'couplet', 'triplet', 'NSVT', 'bigeminy', 'trigeminy']);

// Logs carry ids and fixed reason codes only, never health data.

const text = (v) => (typeof v === 'string' && /^[A-Za-z0-9._-]{1,64}$/.test(v) ? v : null);

function cleanMeta(meta) {
  const hr = Number(meta.avgHr);
  const hrv = Number(meta.rmssd);
  return {
    avgHr: Number.isFinite(hr) && hr >= 20 && hr <= 300 ? Math.round(hr) : null,
    // RMSSD in ms, one decimal. Same ceiling the device document uses.
    rmssd: Number.isFinite(hrv) && hrv >= 0 && hrv <= 1000 ? Math.round(hrv * 10) / 10 : null,
    deviceSerial: text(meta.deviceSerial),
    firmware: text(meta.firmware),
    eventId: text(meta.eventId)
  };
}

/**
 * The model's result an alert strip carries, from its upload metadata.
 * Anything not of the expected shape is null. The model's confidence is
 * never stored: it is not shown to anyone.
 */
function cleanStripMeta(meta) {
  const kind = meta.alertKind;
  return {
    resultCode: typeof kind === 'string' && kind.length <= 32 && ALERT_KIND.test(kind) ? kind : null,
    resultTier: STRIP_TIERS.includes(meta.tier) ? meta.tier : null,
    modelVersion: text(meta.modelVersion)
  };
}

/**
 * Writes the strip's id into its alert, if the alert is there and has no
 * strip yet (the first strip wins). If the alert is not there yet, nothing:
 * alert_raise looks for the strip once it has written the alert. Returns
 * 'linked', 'taken' (another strip has it) or 'no-alert'.
 */
async function linkStripToAlert(patientId, eventId, recordingId) {
  const alertRef = db.doc(`users/${patientId}/events/${eventId}`);
  return db.runTransaction(async (tx) => {
    const snap = await tx.get(alertRef);
    if (!snap.exists) return 'no-alert';
    const stripId = snap.get('stripId');
    if (stripId) return stripId === recordingId ? 'linked' : 'taken';
    tx.update(alertRef, { stripId: recordingId });
    return 'linked';
  });
}

/**
 * A file landed. Validate it fully, then create its document. Invalid
 * files are deleted, so the patient never sees a partial recording.
 */
const onRecordingUploaded = onObjectFinalized({ bucket: ECG_BUCKET }, async (event) => {
  const obj = event.data;
  const match = PATH.exec(obj.name || '');
  if (!match) return;
  const [, patientId, recordingId] = match;

  const file = storage.bucket(obj.bucket).file(obj.name);
  const [buffer] = await file.download();             // 44 KB at most
  const meta = obj.metadata || {};
  const strip = meta.kind === 'event';
  // The ECG of one kind of ectopy the AI found in a wear, for the doctor to
  // confirm the AI's count (task R3). A version 2 file, as a strip.
  const example = meta.kind === 'example';

  let check;
  if (strip && !EVENT_ID.test(meta.eventId || '')) {
    check = { ok: false, reason: 'bad-event-id' };
  } else if (example && !SESSION_ID.test(meta.sessionId || '')) {
    check = { ok: false, reason: 'bad-session-id' };
  } else if (example && !EXAMPLE_KINDS.includes(meta.exampleKind)) {
    check = { ok: false, reason: 'bad-example-kind' };
  } else {
    check = validateRecording({ buffer, kind: meta.kind, nowMs: Date.now() });
  }
  if (!check.ok) {
    logger.warn('recording rejected', { recordingId, reason: check.reason });
    await file.delete({ ignoreNotFound: true });
    return;
  }

  const h = check.header;
  const extra = cleanMeta(meta);
  const ref = db.doc(`users/${patientId}/recordings/${recordingId}`);

  const doc = {
    kind: meta.kind,
    eventId: strip ? meta.eventId : null,
    startedAt: Timestamp.fromMillis(h.startedAtMs),
    durationSec: check.durationSec,
    sampleRateHz: h.sampleRateHz,
    uvPerLsb: Number(h.uvPerLsb.toPrecision(8)),
    storagePath: obj.name,
    avgHr: extra.avgHr,
    rmssd: extra.rmssd,
    deviceSerial: extra.deviceSerial,
    firmware: extra.firmware,
    resultCode: null,
    resultTier: null,
    modelVersion: null,
    saved: false,
    createdAt: FieldValue.serverTimestamp()
  };
  if (strip) {
    Object.assign(doc, cleanStripMeta(meta), {
      complete: check.complete,
      missingSamples: check.missingSamples
    });
  }
  if (example) {
    Object.assign(doc, {
      sessionId: meta.sessionId,
      exampleKind: meta.exampleKind,
      modelVersion: text(meta.modelVersion),
      complete: check.complete,
      missingSamples: check.missingSamples
    });
  }

  let created = true;
  try {
    await ref.create(doc);
  } catch (err) {
    if (err.code !== ALREADY_EXISTS) throw err;
    created = false;                                   // retried event
  }

  // Linked on a retry too, so a crash between create and link loses nothing.
  if (strip) {
    const outcome = await linkStripToAlert(patientId, meta.eventId, recordingId);
    logger.info('strip and alert', { recordingId, eventId: meta.eventId, outcome });
  }
  if (!created) return;

  // only manual recordings are counted (refreshRecordingsCount)
  if (meta.kind === 'manual') await refreshRecordingsCount(patientId, dayKey(h.startedAtMs));
  logger.info('recording accepted', { recordingId });
});

/** The file is gone (patient deleted it, or retention). Remove its document. */
const onRecordingDeleted = onObjectDeleted({ bucket: ECG_BUCKET }, async (event) => {
  const match = PATH.exec(event.data.name || '');
  if (!match) return;
  const [, patientId, recordingId] = match;

  const ref = db.doc(`users/${patientId}/recordings/${recordingId}`);
  const snap = await ref.get();
  if (!snap.exists) return;

  const startedAt = snap.get('startedAt');
  await ref.delete();
  // only manual recordings are counted (refreshRecordingsCount)
  if (startedAt && snap.get('kind') === 'manual') {
    await refreshRecordingsCount(patientId, dayKey(startedAt.toMillis()));
  }
});

// How long each kind of recording nobody saved is kept, after createdAt.
// An example strip is kept as long as the report of its wear (aiReports.js,
// DAILY_RETENTION_MS): a finding is kept with its evidence. Its createdAt is
// never before its wear's start, so it never goes before its report.
const PURGE_AFTER = Object.freeze([
  { kinds: ['manual', 'event'], afterMs: RETENTION_DAYS * DAY_MS },
  { kinds: ['example'], afterMs: DAILY_RETENTION_MS }
]);

/**
 * Deletes recordings the patient did not save: manual recordings and alert
 * strips 90 days after creation, example strips after 2 years.
 * File first, then document: a crash in between leaves a document whose
 * file is missing, which the next run cleans up, never an orphan file.
 */
async function purgeExpiredRecordings({ nowMs, bucketName, batchSize = 200 }) {
  const bucket = storage.bucket(bucketName);
  let purged = 0;

  for (const { kinds, afterMs } of PURGE_AFTER) {
    const cutoff = Timestamp.fromMillis(nowMs - afterMs);
    for (;;) {
      const snap = await db.collectionGroup('recordings')
        .where('saved', '==', false)
        .where('kind', 'in', kinds)
        .where('createdAt', '<', cutoff)
        .limit(batchSize)
        .get();
      if (snap.empty) break;

      for (const doc of snap.docs) {
        await bucket.file(doc.get('storagePath')).delete({ ignoreNotFound: true });
        await doc.ref.delete();
        purged += 1;
      }
      if (snap.size < batchSize) break;
    }
  }

  logger.info('expired recordings purged', { count: purged });
  return purged;
}

const purgeRecordingsDaily = onSchedule(
  { schedule: 'every day 03:00', timeZone: 'Asia/Riyadh' },
  async () => {
    await purgeExpiredRecordings({ nowMs: Date.now(), bucketName: ECG_BUCKET.value() });
  }
);

module.exports = {
  onRecordingUploaded,
  onRecordingDeleted,
  purgeRecordingsDaily,
  purgeExpiredRecordings,
  cleanMeta,
  cleanStripMeta,
  linkStripToAlert,
  text,
  EXAMPLE_KINDS,
  PATH
};
