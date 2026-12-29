const { onCall, HttpsError } = require('firebase-functions/v2/https');
const logger = require('firebase-functions/logger');

const { db, Timestamp } = require('./admin');
const { callerUid } = require('./linkCallables');
const { EVENT_ID } = require('./checks');
const alerts = require('./alerts');

// The names are the app's: httpsCallable('alert_raise') and the others
// (alert_service.dart, alert_outbox.dart, sos_service.dart). Logs carry the
// alert's id and the error code only.

function callable(name, core) {
  // A whole CPU, so that a cold start does not slow an SOS down (admin.js).
  return onCall({ cpu: 1, maxInstances: 3 }, async (request) => {
    const uid = callerUid(request);
    try {
      return await core(db, uid, request.data, Date.now(), { Timestamp });
    } catch (e) {
      if (e instanceof HttpsError) {
        const id = request.data && request.data.eventId;
        logger.info(`${name} refused`, {
          eventId: typeof id === 'string' && EVENT_ID.test(id) ? id : null,
          code: e.code,
          reason: e.message
        });
      }
      throw e;
    }
  });
}

module.exports = {
  alert_raise: callable('alert_raise', alerts.raiseAlert),
  alert_patient_answer: callable('alert_patient_answer', alerts.patientAnswer),
  alert_ack: callable('alert_ack', alerts.ackAlert),
  alert_ambulance: callable('alert_ambulance', alerts.ambulanceAnswer)
};
