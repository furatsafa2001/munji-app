/**
 * The alert timers as Cloud Tasks functions (me-central1, from admin.js),
 * and the live wiring: what alerts.hooks calls after a change.
 *
 * The tests never load this file: they give alertFlow and alertPush a
 * fake queue, a fake FCM and a fixed clock.
 */
const { onTaskDispatched } = require('firebase-functions/v2/tasks');

const { admin, db, Timestamp, FieldValue } = require('./admin');
const alerts = require('./alerts');
const flow = require('./alertFlow');
const push = require('./alertPush');
const { cloudTasksQueue } = require('./alertQueue');

const ctx = {
  db,
  Timestamp,
  FieldValue,
  queue: cloudTasksQueue(),
  get messaging() { return admin.messaging(); }
};
ctx.notify = (notice, patientId, eventId) => push.notify(ctx, notice, patientId, eventId);

alerts.hooks.afterChange = (patientId, eventId, before, after) =>
  flow.onChange(ctx, patientId, eventId, before, after);
alerts.hooks.onRepeat = (patientId, eventId, doc) => flow.onRepeat(ctx, patientId, eventId, doc);

// A failed run (Firestore unavailable...) is tried again; the handlers
// check the alert's state first, so a second run changes nothing.
const OPTIONS = {
  retryConfig: { maxAttempts: 5, minBackoffSeconds: 10, maxBackoffSeconds: 60 },
  rateLimits: { maxConcurrentDispatches: 20 }
};

// [extra]: options of one timer only, over OPTIONS and admin.js's.
const task = (handler, extra = {}) => onTaskDispatched({ ...OPTIONS, ...extra }, async (request) => {
  await handler(ctx, request.data, Date.now());
});

module.exports = {
  // The SOS goes out to the caregivers from here: a whole CPU, as the callables.
  [flow.TIMERS.patientTimeout]: task(flow.patientTimeout, { cpu: 1, maxInstances: 3 }),
  [flow.TIMERS.ambulanceCheck]: task(flow.ambulanceCheck),
  [flow.TIMERS.ambulanceRemind]: task(flow.ambulanceRemind),
  [flow.TIMERS.resend]: task(flow.resend),
  [flow.TIMERS.close]: task(flow.close)
};
