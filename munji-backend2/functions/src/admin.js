const admin = require('firebase-admin');
const { setGlobalOptions } = require('firebase-functions/v2');
const { defineString } = require('firebase-functions/params');

// Every function runs in Doha (me-central1), next to the data. Firestore triggers must
// be in the database's region, and storage triggers in the bucket's.
//
// CPU: the project has 20 vCPU in me-central1, for every function together. 'gcf_gen1'
// gives CPU by memory, about 1/6 vCPU at the default 256 MiB, one request at a time
// (concurrency 1). The emergency functions take a whole one: alertCallables.js and
// alertPatientTimeout in alertTasks.js. See the README, "CPU".
setGlobalOptions({ region: 'me-central1', maxInstances: 10, cpu: 'gcf_gen1' });

if (!admin.apps.length) admin.initializeApp();

const ECG_BUCKET = defineString('ECG_BUCKET');

module.exports = {
  admin,
  db: admin.firestore(),
  storage: admin.storage(),
  FieldValue: admin.firestore.FieldValue,
  Timestamp: admin.firestore.Timestamp,
  ECG_BUCKET
};
