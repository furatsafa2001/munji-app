# Collections — field specification

Firestore does not enforce a schema. This file plus `firestore.rules` **are**
the schema: this defines the shape, the rules enforce it. If they drift apart,
the rules win, because they are what actually runs.

**Writer** column:
- `client` — the app writes it directly
- `server` — Admin SDK only; rules deny all client writes
- `immutable` — set once at creation, never changed

---

## `users/{uid}`

Document ID is the Firebase Auth UID. One document per person, patient or
caregiver.

| Field | Type | Required | Writer | Notes |
|---|---|---|---|---|
| `role` | string | yes | client, immutable | `patient` \| `caregiver` |
| `fullName` | string | yes | client | |
| `phone` | string | yes | client | E.164, `+9665…`. Required from day one — alerts depend on it |
| `email` | string | yes | client | |
| `locale` | string | yes | client | `ar` \| `en` |
| `fcmTokens` | array\<string\> | yes | client | may be empty |
| `createdAt` | timestamp | yes | client, immutable | |
| `disabled` | bool | yes | server | client may create it only as `false`; rules reject any change |
| `devicePaired` | bool | no | client | set once the patient finishes pairing; skips the pairing screen |
| `timeZone` | string | no | client | the phone's zone, e.g. `Asia/Riyadh`, 1–64 characters; the patient's app writes it at sign-in when it changed. The clock of the medicines (`medMissedCheck`); Riyadh when there is none |
| `patient` | map | if patient | mixed | see below |
| `caregiver` | map | if caregiver | mixed | see below |

### `patient` map

| Field | Type | Required | Writer | Notes |
|---|---|---|---|---|
| `dob` | timestamp | no | client | |
| `sex` | string | no | client | |
| `knownConditions` | array\<string\> | no | client | |
| `emergencyNumber` | string | yes | client | `911`. A field, not a constant, so it isn't hardcoded later |
| `caregiverIds` | array\<string\> | yes | **server** | denormalised link — the whole rules model rests on this |

### `caregiver` map

| Field | Type | Required | Writer | Notes |
|---|---|---|---|---|
| `patientIds` | array\<string\> | yes | **server** | mirror of `caregiverIds` |

**Why `caregiverIds` is server-only:** it is the sole thing rules consult to
decide whether a caregiver may read a patient's data. If a client could write
it, any account could grant itself access to any patient by editing its own
document.

---

## `linkCodes/{code}`

**Document ID is the six-digit code itself.** No client read, no client write,
at any privilege level.

| Field | Type | Required | Writer | Notes |
|---|---|---|---|---|
| `patientId` | string | yes | server | |
| `createdAt` | timestamp | yes | server | |
| `expiresAt` | timestamp | yes | server | 10 minutes, as in the design |
| `used` | bool | yes | server | single use; also set when a newer code replaces it |
| `attempts` | number | yes | server | kept for compatibility, not used for limiting |

Six digits is one million combinations. If a client could query this
collection the code space would be exhaustible in minutes, so redemption
happens server-side (`linkCodeRedeem`), never by reading the document.

Limiting is per caregiver, in `linkAttempts/{caregiverId}`
(`windowStart`, `count`): five wrong codes in 15 minutes and that account
cannot redeem until the window passes. A counter on the code itself would
never trip, because someone guessing tries a different code each time.
A patient has at most one live code; asking for a new one retires the old.

---

## `careLinks/{patientId}_{caregiverId}`

**Composite document ID, deliberately.** Rules can then fetch the link by ID
to check permissions, instead of running a query — rules cannot query cheaply.

| Field | Type | Required | Writer | Notes |
|---|---|---|---|---|
| `patientId` | string | yes | server, immutable | |
| `caregiverId` | string | yes | server, immutable | |
| `patientName` | string | yes | server | snapshot at link time, so the caregiver's list needs no extra read |
| `caregiverName` | string | yes | server | snapshot; patients cannot read caregiver profiles |
| `relation` | string? | no | server | `son` `daughter` `spouse` `sibling` `parent` `friend` `other`, chosen by the caregiver |
| `status` | string | yes | server | `pending` \| `active` \| `revoked` |
| `priority` | number | yes | server | 1 = primary, 2 = backup |

| `createdAt` | timestamp | yes | server | |
| `activatedAt` | timestamp | no | server | |
| `revokedAt` | timestamp? | no | server | |
| `revokedBy` | string | no | server | uid of whoever ended it |

There is no `permissions` map. Being linked is the permission: a linked
caregiver sees the patient's data and manages their alarms. Per-feature
toggles were removed because no rule consulted them, and a field that looks
like a control but isn't is worse than no field at all.

Revoking sets `status: 'revoked'` and removes the uid from `caregiverIds`.
The document is kept, never deleted — you want the history of who had access.

---

## Patient data: `users/{patientId}/...`

Everything about one patient lives under their user document, so access and
account deletion work from one path. Full design and reasoning: the
*MUNJI Storage Design* doc. Times are UTC; hour and day keys are Asia/Riyadh.

### `device/current`

One document per patient. A new pairing overwrites it. Written by the app
every 5 seconds while connected (carrying `hr`), at once on
anything the caregiver should know (link up or down, electrode off,
charging, stabilizing, battery low, a reading appearing or disappearing,
heart rate changing by 10 bpm or more), never more than once a second, and
a 5-minute heartbeat while not connected.

| Field | Type | Required | Writer | Notes |
|---|---|---|---|---|
| `status` | string | yes | client | `paired` \| `unpaired` |
| `serial` | string | yes | client | from `0x2A25`, e.g. `MUNJI-3C84270B4F2A` |
| `model` | string | yes | client | `munji-v1` |
| `firmware` | string? | no | client | null until the firmware exposes `0x2A26` |
| `pairedAt` | timestamp | yes | client | `request.time`; changes only with `serial` |
| `connected` | bool | yes | client | phone connected to the patch now |
| `charging` | bool? | no | client | on the charger; the patch does not measure while charging |
| `worn` | bool? | no | client | from the electrode status; null when it is more than 5 minutes old |
| `stabilizing` | bool? | no | client | electrodes on, patch holding the ECG back for 30 s while contact settles |
| `battery` | int | yes | client | 0–100 |
| `hr` | number? | no | client | latest BPM, 20–300; null when no beat in the last 5 s |
| `rmssd` | number? | no | client | no longer written (v3.7). HRV is shown from the latest recording, not live. Kept in the rules so older app builds still work |
| `lastSeenAt` | timestamp | yes | client | must equal `request.time` |

Caregiver app: `lastSeenAt` older than 15 minutes means "no recent data".
`hr` is only current when `connected` is true and `lastSeenAt` is under 20
seconds old (several missed 5-second writes); otherwise the reading is
shown as not current.

### `recordings/{recordingId}`

Created by `onRecordingUploaded` only after the `.ecg` file passes
validation. File: `patients/{patientId}/recordings/{recordingId}.ecg`
(format in `functions/src/ecgFormat.js`: version 1 for `manual`, version 2
for `event` and `example`). An `event` recording is an alert's strip: the ECG
from 30 s before the alert to 30 s after it, with its gaps marked, never
filled. An `example` recording is the ECG (10 s) of one kind of ectopy the AI
found in a wear, the first of that kind each day: the doctor reads it to
confirm the AI's count, which is not exact enough to stand alone.

| Field | Type | Writer | Notes |
|---|---|---|---|
| `kind` | string | server | `manual` (30 s) \| `event` (an alert's strip, at most 60 s) \| `example` (an example strip of a wear, at most 60 s) |
| `eventId` | string? | server | event strips only: the alert's id, `users/{uid}/events/{eventId}` (32 lowercase hex, upload metadata). `example`: null |
| `sessionId` | string | server | example strips only: the wear, `users/{uid}/aiReports/{sessionId}` (32 lowercase hex, upload metadata) |
| `exampleKind` | string | server | example strips only: `PAC` \| `PVC` \| `couplet` \| `triplet` \| `NSVT` \| `bigeminy` \| `trigeminy` (upload metadata; `recordings.js` `EXAMPLE_KINDS`, `storage.rules`) |
| `startedAt` | timestamp | server | from the file header: the first sample, even a missing one |
| `durationSec` | number | server | `manual`: 30. `event`: its real length, samples / 250 (up to 60, may be fractional) |
| `complete` | bool | server | event and example strips only. `false`: the wear ended before the window's end, so the strip is shorter |
| `missingSamples` | int | server | event and example strips only. Samples marked missing in the file (Bluetooth, patch or intended gap) |
| `sampleRateHz` | number | server | 250 |
| `uvPerLsb` | number | server | from the file header |
| `storagePath` | string | server | |
| `avgHr` | number? | server | from upload metadata |
| `rmssd` | number? | server | HRV over the recording, ms, from upload metadata. Premature beats are left out; null when too few clean beats or too many irregular ones. This is the only HRV the app shows (home screens and reports) |
| `deviceSerial`, `firmware` | string? | server | traceability |
| `resultCode`, `resultTier`, `modelVersion` | string? | server | `manual`: null. `event`: from upload metadata (`alertKind`, e.g. `VF/VT`; `tier`, `emergent` \| `urgent`; `modelVersion`), null when missing or not of that shape. `example`: `resultCode` and `resultTier` null, `modelVersion` from upload metadata. The model's confidence is never stored |
| `saved` | bool | **patient** | the only field a client may change |
| `createdAt` | timestamp | server | |

Unsaved `manual` and `event` recordings are deleted 90 days after
`createdAt` by `purgeRecordingsDaily`; unsaved `example` strips after 2 years
(`DAILY_RETENTION_MS`, as their wear's report: a finding is kept with its
evidence). Deleting the file deletes the document. `daily.recordingsCount`
counts manual recordings only (reports show it as the resting recordings);
strips are not counted.

### `events/{eventId}`

One alert: the AI's, or the patient's SOS button. Server only: the apps
read it, and every change goes through a callable (`src/alerts.js`):
`alert_raise` (patient), `alert_patient_answer` (patient), `alert_ack` and
`alert_ambulance` (a caregiver in `patient.caregiverIds`). The id is the
phone's, 32 lowercase hex, so a repeated `alert_raise` is the same alert:
it answers with the state and changes nothing. Every field is written on
creation, `null` when not set yet, except the two the timers add
(`ambulanceAskedAt`, `reminderAt`). All four answer
`{status, closeReason, ack, ambulance}`, the `at` in `ack` and `ambulance`
in milliseconds.

| Field | Type | Writer | Notes |
|---|---|---|---|
| `kind` | string | server, from the phone | `AiAlertOut`'s code (`VF/VT`, `AF/AFL`, `check_patch`...) or `sos`. Must be in `functions/src/alertKinds.json` (the app's `alertKinds` without `poor_signal` and `small_signal`, which stay on the patient's phone) |
| `tier` | string | server | `emergent` \| `urgent` \| `tech`, from `alertKinds.json`; the phone's `tier` is ignored (logged when it differs) |
| `flow` | string | server | `now` \| `ask_patient_first`, from the request's `caregiver`. Only an urgent alert can ask first; emergent and tech are always `now`, and an urgent one with no or an unknown value is `now` |
| `source` | string | server | `sos` for the SOS, `ai` for every other kind |
| `detectedAt` | timestamp | phone | from the request's milliseconds. More than an hour before the server's clock: refused (`failed-precondition`), nothing written. Checked on creation only |
| `createdAt` | timestamp | server | |
| `hrAtEvent` | number? | phone | 20–300, else null |
| `modelVersion` | string? | phone | `ai` only, same check as the recordings' (`checks.js`). Missing or not of that shape: null, and the alert is kept. `sos`: null |
| `status` | string | server | first: emergent and urgent `now` → `sent`; urgent `ask_patient_first` → `asking_patient`; tech → `notified` (closed from the start). Then `asking_patient` → `patient_ok` or `sent`; `sent` (or `asking_patient`) → `acknowledged` → `closed` |
| `patient` | map? | server | `{askedAt, answer: 'ok' \| 'symptoms' \| null, answeredAt}`, while or after asking. `alert_patient_answer` is taken only in `asking_patient`; later it answers with the state |
| `sentAt` | timestamp? | server | when it went to the caregivers: on creation (`sent`), or on the answer `symptoms` |
| `ack` | map? | server | `{by, byName, at}`: the first caregiver who took it (a transaction; the others are answered with it). `byName` is the first name only. Taken in `sent` or `asking_patient` |
| `ambulance` | map? | server | `{answer: 'yes' \| 'no', by, byName, at}`: the first answer, never changed. Not taken on a closed alert |
| `sends` | map | server | `{count, lastAt, sms}`, `{0, null, 0}` on creation. `count`: the resends that went out (12 at most), `lastAt` the last one. `sms` stays 0 while the SMS is off (`alertPush.js`, `SMS_ON`) |
| `ambulanceAskedAt` | timestamp | server | absent until `alertAmbulanceCheck` asked the caregivers about the ambulance; marks that it was asked, once |
| `reminderAt` | timestamp | server | absent until `alertAmbulanceRemind` sent the 997 reminder; marks that it went, once |
| `stripId` | string? | server | the alert's strip, `recordings/{stripId}`. Written by whichever comes second: `onRecordingUploaded` when the alert is already there, or `alert_raise` when the strip came first (the oldest strip with the same `eventId`). The first strip wins; it never changes after |
| `closedAt` | timestamp? | server | |
| `closeReason` | string? | server | `patient_ok`; `handled` (acknowledged and the ambulance answer `yes`, in either order); `timeout` (an hour out, `alertClose`) |

Closed: `notified`, `patient_ok` or `closed`, as `isClosed` in the app.

**Timers** (`src/alertFlow.js`, Cloud Tasks in `me-central1`). Added after
the change that calls for them, each with a fixed id (a hash of the
patient, the alert, the timer and the resend's number), so a repeat adds
nothing. Each reads the alert in a transaction and acts only if its state
still calls for it. A tech alert, or a closed one, gets none.

| When | Task function | Does |
|---|---|---|
| `asking_patient` | `alertPatientTimeout`, `askedAt` + 30 s | still asking: `sent`, `sentAt`, then the timers below |
| out to the caregivers (`sent`, or taken while asking) | `alertAmbulanceCheck`, + 1 min | no ambulance answer yet: `ambulanceAskedAt`, push `ambulance_ask` |
| | `alertAmbulanceRemind`, + 2 min | `ambulance` null or `no`: `reminderAt`, push `ambulance_remind` (the 997 reminder) |
| | `alertResend` n = 1…12, + n × 5 min | not taken and `sends.count` < n: `sends.count` + 1, `sends.lastAt`, push `resend` |
| | `alertClose`, + 1 h 10 s | still open: `closed`, `timeout`, `closedAt` |

**Pushes** (`src/alertPush.js`): FCM to the `fcmTokens` of every caregiver
in `patient.caregiverIds`, in each one's `locale`, with the patient's
first name only and the alert's time in Riyadh. `alert` (first `sent`),
`resend`, `patient_ok`, `ambulance_ask`, `ambulance_remind`, `tech`. Data:
`{type: 'munji_alert', notice, patientId, eventId, kind, tier}`. Android
channel `munji_alerts`. A token FCM says is dead is removed from its
owner's `fcmTokens`.

### `aiReports/{sessionId}`

The AI's report of one wear (task R3): the latest the phone sent. The AI's
report is cumulative, so the latest holds everything before it. Server only:
written by the callable `ai_report_save` after its checks; read by the
patient and their linked caregivers. Once a `final` or `error` report is
stored, the document never changes. TTL on `expireAt`.

| Field | Type | Notes |
|---|---|---|
| `sessionId` | string | the wear: 32 lowercase hex, made by the phone at each AI session's start. The document id |
| `kind` | string | `periodic` (every 300 s of signal) \| `snapshot` (the app went to the background) \| `final` (the wear's end) \| `error` (the session failed) |
| `atSec` | number | the report's position in the wear, in the session's seconds |
| `startedAt` | timestamp | the wall time of the wear's first sample, as the phone knew it at this report. A time `t` of the report (session seconds) is `startedAt + t` |
| `modelVersion` | string | the AI's version (`aiModelVersion`) |
| `schemaVersion` | int | 1 |
| `json` | string | `DecisionLayer.report()` as JSON text, at most 900,000 bytes (UTF-8). A string because Firestore cannot keep its arrays of arrays |
| `sizeBytes` | int | the size of `json` in UTF-8 bytes |
| `createdAt` | timestamp | the first save of this wear |
| `updatedAt` | timestamp | the last change |
| `expireAt` | timestamp | `startedAt` + 2 years (`DAILY_RETENTION_MS`, as `daily`) |

A save replaces the stored report only when it is newer: a higher `atSec`,
or the same `atSec` with another kind. A lower `atSec`, the same `atSec` and
kind, or anything after a `final` or `error` changes nothing. The answer is
always the stored `{kind, atSec}`. The AI's numbers do not replace the
doctor's reading: the example strips (`recordings`, kind `example`) carry
the ECG of each kind it counted.

### `hourly/{yyyyMMddHH}`

Written by the app once per finished hour, create only. TTL on `expireAt`.

| Field | Type | Notes |
|---|---|---|
| `hourStart` | timestamp | on the hour; id must be its Riyadh hour |
| `dayKey` | string | first 8 characters of the id |
| `hrAvg`, `hrMin`, `hrMax` | number? | 20–300, null when not monitored. `hrAvg` over every beat; `hrMin` and `hrMax` from one-minute averages (minutes with at least 10 beats), so one premature beat is not the hour's maximum |
| `hrvAvg` | number? | no longer written (v3.7): HRV comes from the recordings |
| `qualityPct` | number? | null until the quality gate runs on the phone |
| `monitoredMin`, `leadOffMin`, `chargingMin`, `disconnectedMin` | int | sum ≤ 60. `leadOffMin` includes the 30 s stabilizing period after the electrodes go on |
| `expireAt` | timestamp | exactly `hourStart` + 90 days |
| `createdAt` | timestamp | `request.time` |

### `daily/{yyyyMMdd}`

Server only. `onHourlyCreated` rebuilds the vitals from all of the day's
hours; recording triggers keep `recordingsCount` (manual recordings only). Fields: `dayKey`, `date`,
the hourly fields aggregated (HR weighted by `monitoredMin`),
`hoursReported`, `recordingsCount`, `updatedAt`, `expireAt` (+2 years, TTL).

---

## `medDoses/{patientId}_{medKey}_{yyyyMMdd}_{HHmm}`

One dose of one medicine, on the patient's clock (`timeZone`). The app
creates it when the patient or a linked caregiver presses "أخذته" / "Taken";
`medMissedCheck` creates it (or adds to it) when nobody did within 30
minutes. Read by the patient and linked caregivers. Never deleted by a
client: TTL on `expireAt`.

| Field | Type | Required | Writer | Notes |
|---|---|---|---|---|
| `patientId` | string | yes | client or server, immutable | must be the id's |
| `medKey` | string | yes | client or server, immutable | must be the id's; never holds `_` |
| `scheduledAt` | timestamp | yes | client or server, immutable | the dose's time |
| `expireAt` | timestamp | yes | client or server, immutable | `scheduledAt` + 90 days exactly (the rules check it) |
| `takenAt` | timestamp | no | client, once | `request.time`; never changed once written |
| `takenBy` | string | with `takenAt` | client, once | the writer's uid |
| `takenByRole` | string | with `takenAt` | client, once | `patient` \| `caregiver`, the writer's |
| `missedNotifiedAt` | timestamp | no | server | the caregivers were told; never told twice |

---

## `accountDeletions/{uid}`

A deletion that is still going. Written by `deleteAccount` before anything
is deleted, removed once the sign-in account is gone. Server only.

| Field | Type | Required | Writer | Notes |
|---|---|---|---|---|
| `requestedAt` | timestamp | yes | server | the first try |
| `attempts` | int | yes | server | tries so far; from 24 on the sweep logs `stuck` |
| `lastAttemptAt` | timestamp | yes | server | the sweep takes markers whose last try is more than 15 minutes old |
| `lastStep` | string? | yes | server | the step that failed: `links` \| `codes` \| `profile` \| `files` \| `audit` \| `auth`; null while a try is going |
| `lastCode` | string? | yes | server | that step's error code |

---

## `linkAttempts/{caregiverId}`

Failed redemption counter. Server only; deleted on a successful link.

---

## `auditLog/{logId}`

Append-only. No client read, no client write.

| Field | Type | Required | Writer | Notes |
|---|---|---|---|---|
| `actorId` | string | yes | server | uid, or `system` |
| `actorRole` | string | yes | server | `patient` \| `caregiver` \| `system` |
| `action` | string | yes | server | see list below |
| `targetType` | string | yes | server | collection name |
| `targetId` | string | yes | server | |
| `at` | timestamp | yes | server | |
| `meta` | map | no | server | free-form context |

Actions: `link_created`, `link_revoked`, `device_paired`, `recording_created`,
`recording_read`, `alert_sent`, `view_patient`, `account_deleted` (id
`account_deleted_{uid}`, one per account).

---

## Retired

Top-level `devices`, `events`, `recordings`, `vitalsDaily` and `alerts` are
gone. The default deny rule covers them.
