# MUNJI Backend

Firestore schema, security rules, and emulator tooling.

Two-person team. Everything here exists because it does work — nothing is
here as ceremony.

---

## Environments

**Emulator** — where you actually work. Instant, free, wiped every run.

**`munji-dev`** — one cloud project in `me-central1` (Doha), agreed with the
client. Exists because a phone doing BLE pairing can't reach `localhost` on
your laptop, so the mobile app needs a real endpoint.

That's it for now. **A Firestore location is permanent**, so a production
project, and whether it stays in Doha or moves to `me-central2` (Dammam),
is decided deliberately before real patients, not by accident.

---

## Getting started

```bash
npm install
npm install -g firebase-tools

npm run emu          # emulators + UI on :4000
npm run seed         # second terminal
npm run test:rules   # rules suite against the emulator
```

Seeded accounts, password `Test1234!`:

```
safa.khan@email.com    patient    linked to Nora, device dev_4F2A
ahmed.khan@email.com   patient    linked to Nora, device dev_7B11
nora.khan@email.com    caregiver  linked to both
```

Live link code: `482913` (for Safa), expires 10 minutes after seeding.
Nora is already linked to Safa, so to try redeeming it, sign up a new
caregiver account in the app and enter the code. Seeded accounts start
with their email verified.

---

## Collections

Built now. Patient data lives under the patient's own document, so access
and account deletion work from one path (full field list in
`schema/collections.md`):

| Path | Purpose |
|---|---|
| `users/{uid}` | patient and caregiver profiles |
| `users/{uid}/device/current` | paired patch: connection, battery, charging, latest HR and HRV for the caregiver |
| `users/{uid}/recordings/{id}` | ECG capture metadata (manual recordings and alert strips); the file is in Storage |
| `users/{uid}/hourly/{yyyyMMddHH}` | hourly summary written by the phone |
| `users/{uid}/daily/{yyyyMMdd}` | daily summary built by a function |
| `users/{uid}/events/{eventId}` | one alert (the AI's or the SOS), changed only by the alert functions |
| `linkCodes` | 6-digit pairing code, server-only |
| `linkAttempts` | redemption rate limit, server-only |
| `careLinks` | patient ↔ caregiver relationship |
| `medAlarms/{patientUid}_{medKey}` | medicine reminders, set by the patient or a linked caregiver |
| `auditLog` | append-only trail |

**Deny-rules ship before a collection is built.** A collection with no rule is writable
by anyone the moment it's created. Deny first, open later — it costs nothing
today and closes a hole you'd never think to look for.

---

## Build order

1. Rules + emulator + seed **← done**
2. Auth and account creation **← done** (`src/accounts.js`)
3. Patient data under `users/{uid}`, Storage rules, recording validation,
   hourly and daily summaries **← done**
4. Linking (`linkCodeGenerate` / `linkCodeRedeem` / `linkRevoke`) and
   account deletion **← done**. App Check **← not yet**

### Functions (`functions/`)

| Function | Trigger | Does |
|---|---|---|
| `onRecordingUploaded` | Storage finalize | validates the `.ecg`, creates `users/{uid}/recordings/{id}`; for an alert strip, writes `stripId` into its alert if the alert is there |
| `onRecordingDeleted` | Storage delete | removes the document |
| `purgeRecordingsDaily` | 03:00 Riyadh | deletes unsaved recordings after 90 days |
| `onHourlyCreated` | Firestore create | rebuilds `users/{uid}/daily/{day}` |
| `linkCodeGenerate` | callable | patient gets a 6-digit code, valid 10 minutes; retires any earlier one |
| `linkCodeRedeem` | callable | caregiver redeems it; 5 wrong codes per 15 minutes per caregiver |
| `linkRevoke` | callable | either side ends a link |
| `accountDelete` | callable | the user deletes their account, links, data and files |
| `accountResume` | callable | an account the app finds without a profile: with a deletion marker, finishes the deletion (`deleted`); without one, `none` and nothing changes |
| `accountDeletionSweep` | every hour | finishes every deletion whose last try is more than 15 minutes old; logs `stuck` from 24 tries on, and keeps trying |
| `medMissedCheck` | every 5 minutes | a dose not marked as taken 30 minutes after its time: one push to the linked caregivers (not after 150 minutes) |
| `alert_raise` | callable | the patient's phone raises an alert (AI or SOS); the same id twice is the same alert; links a strip that came first |
| `alert_patient_answer` | callable | the patient answers `ok` or `symptoms`, only while asked |
| `alert_ack` | callable | a linked caregiver takes the alert; the first one wins |
| `alert_ambulance` | callable | a linked caregiver answers `yes` or `no`; closes the alert when it was taken and `yes` |
| `alertPatientTimeout` | Cloud Tasks | 30 s and the patient did not answer: out to the caregivers |
| `alertAmbulanceCheck` | Cloud Tasks | a minute out: push "did you call the ambulance?" |
| `alertAmbulanceRemind` | Cloud Tasks | two minutes out, no `yes`: the 997 reminder, as a push (the SMS is off) |
| `alertResend` | Cloud Tasks | every 5 minutes while nobody took it, 12 at most |
| `alertClose` | Cloud Tasks | an hour out and still open: closed, `timeout` |

The alerts' pushes go to the linked caregivers' phones (`fcmTokens`), on
the Android channel `munji_alerts`. The task functions are camelCase: each
one's Cloud Tasks queue takes the function's name, and a queue name may not
hold an underscore. The first deploy enables the Cloud Tasks API.

**Deleting an account** goes data first, the sign-in account last. Before
anything is deleted it writes `accountDeletions/{uid}` (server only), with
the step and error code of a failure; every step may run again (the
`auditLog` entry has the fixed id `account_deleted_{uid}`). The marker goes
once the sign-in account is gone. So a deletion that stops half way is
finished by the sweep, or by `accountResume` when the person opens the app.

**Missed doses.** The app records a dose in `medDoses` when the patient (or
a linked caregiver) presses "أخذته" / "Taken". `medMissedCheck` works on the
patient's clock (`users/{uid}.timeZone`, Riyadh when there is none) and
writes `missedNotifiedAt` in a transaction before the push, so a dose is
told once at most. The push names the patient's first name and the time,
never the medicine. The decisions (30 minutes, 150, 90 days) are in
`src/medTime.js`. Known limit: it reads every switched-on medicine every 5
minutes; at scale, keep the next due time on each medicine instead.

All run in `me-central1` (Doha). The bucket name comes from `functions/.env`
(`ECG_BUCKET`), and the app must use the same bucket.

**CPU.** The project has **20 vCPU in `me-central1`** for every function
together (Cloud Run: Total CPU allocation, 20,000 milli vCPU), and the
increase was turned down for now. A function on its default (1 vCPU per
instance) filled it in a full deploy. So:

| Functions | `cpu` | `maxInstances` | Requests at once per instance |
|---|---|---|---|
| `alert_raise`, `alert_patient_answer`, `alert_ack`, `alert_ambulance`, `alertPatientTimeout` | 1 | 3 | default (80) |
| every other one (`setGlobalOptions` in `src/admin.js`) | `gcf_gen1` (by memory: about 1/6 vCPU at 256 MiB) | 10 | 1 |

The five carry an SOS: a whole CPU so a cold start does not slow it down.
`functions/test/options.test.js` checks these settings. One instance of
each is about 7.7 vCPU; every function at its `maxInstances` would still
be above 20, so a heavy load can fill the quota. **The production project
needs its CPU increase asked for early**, before real patients.

```bash
npm --prefix functions install
npm run test:functions     # unit tests, no emulator needed
npm run test:links         # linking against the Firestore emulator
npm run test:recordings    # the recording trigger against the Firestore and Storage emulators
npm run test:alerts        # the alert functions, timers and pushes against the Firestore emulator
npm run test:meds          # the missed-dose check and its push against the Firestore emulator
npm run emu                # now also starts functions + storage
npm run seed               # uploads a sample recording; the trigger validates it
```

**Alert strips.** When the decision layer raises an alert it keeps the ECG
from 30 s before to 30 s after it. The app uploads it as an `event`
recording: format version 2 (`ecgFormat.js`), at most 60 s, gaps marked
and never filled, the alert's `eventId` in the upload metadata. The
trigger checks it like a manual recording, stores the model's result with
it, and links it to the alert (`stripId`). Kept 90 days unless saved.

TTL on `hourly.expireAt`, `daily.expireAt`, `aiReports.expireAt` and
`medDoses.expireAt` is declared in `firestore.indexes.json`. If the deploy
rejects the `ttl` key, set it with
`gcloud firestore fields ttls update expireAt --collection-group=hourly --enable-ttl`
(and the same for the others).

---

## Accounts

`src/accounts.js` is the reference implementation. The mobile app follows
these steps exactly; this file defines what a valid `users` document is.

```
signUp(auth, db, params)      create account + profile, roll back on failure
signIn(auth, db, email, pw)   sign in, return the profile
repairProfile(auth, db, p)    finish an account whose profile write failed
getProfile(db, uid)
signOutUser(auth)
```

**Why rollback.** Creating an account is two writes — the Auth record and
the `users` document — and a client cannot make them atomic. If the second fails we delete the first, because an Auth account with
no profile is worse than no account: the person can sign in and the app has
nothing to show. If the rollback itself fails, `signIn` throws
`profile-missing` and the app calls `repairProfile`.

**Why validation is duplicated.** `validate()` mirrors `firestore.rules`.
The rules are the real gate — they run whatever client is talking. The local
checks exist so the user sees "Phone must be in international format"
instead of "permission denied".

Run with the emulator up:

```bash
npx jest tests/accounts.test.js --runInBand
```

Step 4 is the first point where the mobile app stores something real.

---

## Indexes

Composite indexes only for queries that need them: caregiver links, the
day's count of manual recordings (`kind` + `startedAt`), the
collection-group queries that find expired unsaved recordings, and a
patient's doses of the day (`medDoses`: `patientId` + `scheduledAt`). Firestore errors on a missing composite
index and prints the exact index to add, so there's no reason to guess ahead
of a real query — speculative indexes just cost write throughput on every
document you touch.

---

## Rules

**Clients never write clinical data.** `events`, `recordings` and `daily`
are server-written. The phone writes only what it measures: `device/current`
and `hourly`, both shape-checked with server timestamps. A client that can write an event can
fabricate a cardiac emergency, or hide a real one.

**The care relationship is server-written.** `caregiverIds` is denormalised
onto the patient document so rules can check membership without a query, and
only `linkCode_redeem` and `link_revoke` may touch it.

**Profiles have a fixed shape.** A `users` document may hold only the
listed top-level fields, and `disabled` is server-written: a client may
create it only as `false` and can never change it, so a suspended account
cannot lift its own suspension.

**Being linked is the permission.** There are no per-feature toggles. A
caregiver the patient has linked can see their data and manage their
medication alarms — setting a parent's reminders is the ordinary case, not
an elevated one. `permissions` was removed from `careLinks` because no rule
consulted it: a field that looks like a control but isn't is worse than no
field at all.

**No duplicate medicines.** A `medAlarms` document ID is
`{patientUid}_{medKey}`, where `medKey` is the medicine name normalised —
lowercased, spaces stripped, Arabic letter variants folded. So "Aspirin 100
mg" added by the patient and "aspirin 100mg" added by the caregiver resolve
to the same ID, and the second write is rejected instead of producing two
reminders for one dose. This is enforced by the database, not by a warning
message, so there is no timing window where both writes succeed. The app adds
in a transaction (read, then create), so the person who added a medicine
cannot overwrite their own reminder either. Reading an id with no document is
therefore allowed, to the patient and their linked caregivers only.

**Revocation.** Removing the caregiver's uid from `caregiverIds` is what
ends access — every rule reads that list, so the effect is immediate across
profile, device, alarms and recordings. The `careLink` document stays,
marked `revoked`, because who had access and when is worth keeping.

**One device per patient.** The device lives at `users/{uid}/device/current`,
a single fixed id, so pairing a new device overwrites the old one. Two active devices for
one patient are impossible by construction rather than by a check somebody
has to remember to write.

The test suite covers both — every rule has an allow case and a deny case. A
rule with only a positive test proves nothing; a wide-open rule passes it too.

---

## Why `auditLog` this early

Not for compliance. For debugging.

When an alert doesn't reach a caregiver, you need to know whether the event
fired, whether the SMS was queued, whether the provider accepted it, and
whether the call connected. Reconstructing that from logs after the fact is
miserable. Writing it down as it happens is cheap.

It becomes a compliance artifact later. Right now it's a debugging tool.

---

## Decisions, and when to revisit them

| Decision | Why | Revisit |
|---|---|---|
| Direct Firestore + callable functions, no REST | Caregiver dashboard runs on realtime listeners; REST would force polling | — |
| `me-central1` (Doha) | Nearest low-latency region, self-serve; agreed with the client | before real patients |
| Functions on `gcf_gen1` CPU, the 5 SOS ones on 1 vCPU | The region's 20 vCPU quota; the increase was turned down | when the quota is raised, and for production |
| No production project yet | Firestore location is permanent | before real patients |
| Email + password auth | Phone OTP means paying for a second SMS route before the Unifonic sender ID is live | once Unifonic is set up |
| On-phone inference (TFLite) | A network gap must not become a monitoring gap; the server only stores results | — |
| Firebase | Fastest path for two people; exit cost is real and accepted | if KSA residency becomes hard |
