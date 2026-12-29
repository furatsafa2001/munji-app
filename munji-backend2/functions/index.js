/**
 * MUNJI Cloud Functions. Everything runs in me-central1 (Doha), next to the data (see src/admin.js).
 *
 *   onRecordingUploaded   storage finalize: validate .ecg, create its document
 *   onRecordingDeleted    storage delete: remove the document
 *   purgeRecordingsDaily  03:00 Riyadh: delete unsaved recordings after 90 days
 *   onHourlyCreated       firestore: rebuild the day's summary
 *   linkCodeGenerate      callable: patient gets a 6-digit link code
 *   linkCodeRedeem        callable: caregiver redeems it
 *   linkRevoke            callable: either side ends a link
 *   accountDelete         callable: the user deletes their account and data
 *   accountResume         callable: an account without a profile finishes its deletion
 *   accountDeletionSweep  every hour: finishes the deletions that stopped half way
 *   medMissedCheck        every 5 minutes: a dose not marked 30 minutes after its time → push
 *   ai_report_save        callable: the patient's phone saves the AI's report of a wear
 *   alert_raise           callable: the patient's phone raises an alert (AI or SOS)
 *   alert_patient_answer  callable: the patient answers the symptom question
 *   alert_ack             callable: a linked caregiver takes the alert, first one wins
 *   alert_ambulance       callable: a linked caregiver says whether the ambulance was called
 *   alertPatientTimeout   task: 30 s and the patient did not answer → out to the caregivers
 *   alertAmbulanceCheck   task: a minute out, ask the caregivers about the ambulance
 *   alertAmbulanceRemind  task: two minutes out, no 'yes' → the 997 reminder
 *   alertResend           task: every 5 minutes while nobody took it, 12 at most
 *   alertClose            task: an hour out → closed, timeout
 *
 * The alert callables keep the app's names (httpsCallable('alert_raise')...).
 * The task functions are camelCase: each one's Cloud Tasks queue takes its
 * name, and a queue name may not hold an underscore. Requiring alertTasks
 * also connects the timers and the pushes to the callables.
 */

const recordings = require('./src/recordings');
const summaries = require('./src/summaries');
const linkCallables = require('./src/linkCallables');
const accounts = require('./src/accounts');
const aiReports = require('./src/aiReports');
const alerts = require('./src/alertCallables');
const alertTasks = require('./src/alertTasks');
const medMissed = require('./src/medMissed');

exports.onRecordingUploaded = recordings.onRecordingUploaded;
exports.onRecordingDeleted = recordings.onRecordingDeleted;
exports.purgeRecordingsDaily = recordings.purgeRecordingsDaily;
exports.onHourlyCreated = summaries.onHourlyCreated;
exports.linkCodeGenerate = linkCallables.linkCodeGenerate;
exports.linkCodeRedeem = linkCallables.linkCodeRedeem;
exports.linkRevoke = linkCallables.linkRevoke;
exports.accountDelete = accounts.accountDelete;
exports.accountResume = accounts.accountResume;
exports.accountDeletionSweep = accounts.accountDeletionSweep;
exports.medMissedCheck = medMissed.medMissedCheck;
exports.ai_report_save = aiReports.aiReportSave;
exports.alert_raise = alerts.alert_raise;
exports.alert_patient_answer = alerts.alert_patient_answer;
exports.alert_ack = alerts.alert_ack;
exports.alert_ambulance = alerts.alert_ambulance;
exports.alertPatientTimeout = alertTasks.alertPatientTimeout;
exports.alertAmbulanceCheck = alertTasks.alertAmbulanceCheck;
exports.alertAmbulanceRemind = alertTasks.alertAmbulanceRemind;
exports.alertResend = alertTasks.alertResend;
exports.alertClose = alertTasks.alertClose;
