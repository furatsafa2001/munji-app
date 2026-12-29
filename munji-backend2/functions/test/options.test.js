// What goes to the deploy for each function (task C1, 29 Dec 2026): its CPU,
// instances, concurrency and region, as firebase-functions v2 puts them in
// `__endpoint`. The project has 20 vCPU in me-central1 for every function
// together (README, "CPU").
//
// Above each test: what it should give, written before the first run. Below
// the expectation: what the run gave.

// Loading index.js needs a project and the bucket parameter; placeholders,
// nothing is called.
process.env.GCLOUD_PROJECT = process.env.GCLOUD_PROJECT || 'demo-options';
process.env.ECG_BUCKET = process.env.ECG_BUCKET || 'demo-options.example';

const fns = require('../index');
const { admin } = require('../src/admin');

afterAll(() => Promise.all(admin.apps.map((a) => a.delete())));

// The SOS path: a whole CPU each.
const EMERGENCY = [
  'alert_raise',
  'alert_patient_answer',
  'alert_ack',
  'alert_ambulance',
  'alertPatientTimeout'
];

// Every function index.js exports today (acf2fab), by name.
const ALL = [
  'onRecordingUploaded',
  'onRecordingDeleted',
  'purgeRecordingsDaily',
  'onHourlyCreated',
  'linkCodeGenerate',
  'linkCodeRedeem',
  'linkRevoke',
  'accountDelete',
  'accountResume',
  'accountDeletionSweep',
  'medMissedCheck',
  'ai_report_save',
  'alert_raise',
  'alert_patient_answer',
  'alert_ack',
  'alert_ambulance',
  'alertPatientTimeout',
  'alertAmbulanceCheck',
  'alertAmbulanceRemind',
  'alertResend',
  'alertClose'
];

const OTHERS = ALL.filter((n) => !EMERGENCY.includes(n));
const endpoint = (name) => fns[name].__endpoint;

// A value as the deploy gets it. firebase-functions marks the options a
// function does not set (memory, concurrency...) as RESET_VALUE, and
// stackToWire (runtime/manifest.js) sends that as null: the platform's
// default.
const wire = (v) => (v && typeof v.toJSON === 'function' ? v.toJSON() : v);

// C4: exactly the 21 functions of today, by name, no more and no fewer.
// Expected: the sorted names equal ALL sorted; 21 of them.
// Result: passed on the first run (29 Dec 2026).
test('C4: the 21 exported functions, by name', () => {
  expect(Object.keys(fns).sort()).toEqual([...ALL].sort());
  expect(Object.keys(fns)).toHaveLength(21);
  expect(OTHERS).toHaveLength(16);
});

// C1: the 5 of the SOS path → cpu 1, maxInstances 3.
// Expected: { cpu: 1, maxInstances: 3 } for each.
// Result: passed on the first run (29 Dec 2026).
test.each(EMERGENCY)('C1: %s has a whole CPU, 3 instances at most', (name) => {
  const e = endpoint(name);
  expect({ cpu: e.cpu, maxInstances: e.maxInstances }).toEqual({ cpu: 1, maxInstances: 3 });
});

// C2: the other 16 → cpu 'gcf_gen1', maxInstances 10 (from admin.js).
// Expected: { cpu: 'gcf_gen1', maxInstances: 10 } for each.
// Result: passed on the first run (29 Dec 2026).
test.each(OTHERS)('C2: %s is on gcf_gen1, 10 instances at most', (name) => {
  const e = endpoint(name);
  expect({ cpu: e.cpu, maxInstances: e.maxInstances })
    .toEqual({ cpu: 'gcf_gen1', maxInstances: 10 });
});

// C3: every one in me-central1; none with gcf_gen1 asks for concurrency
// above 1 (none sets it, so null: the default, 1 below a whole CPU); and none
// sets its memory, so the default 256 MiB that the 1/6 vCPU assumes.
// Expected: region ['me-central1'] for all 21; concurrency null or ≤ 1 where
// cpu is gcf_gen1; availableMemoryMb not set (null or absent) for all.
// Result: the 21 failed on the first run, from the test, not the options:
// it compared the raw values, and firebase-functions keeps an option that is
// not set as a RESET_VALUE object, which the deploy gets as null. The check
// now reads each value as the deploy does (wire); the expectation is the
// same. Passed on the second run (29 Dec 2026).
test.each(ALL)('C3: %s is in me-central1, one request at a time on gcf_gen1', (name) => {
  const e = endpoint(name);
  expect(e.region).toEqual(['me-central1']);
  if (e.cpu === 'gcf_gen1') {
    const concurrency = wire(e.concurrency);
    expect(concurrency == null || concurrency <= 1).toBe(true);
  }
  expect(wire(e.availableMemoryMb) == null).toBe(true);
});
