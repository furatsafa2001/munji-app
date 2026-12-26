# Munji app

## Run during development (local emulator)

1. In `munji-backend2`: `npm run emu` (leave it running)
2. Once, after the emulator starts: `npm run seed`
3. Here: `./scripts/run_emulator.sh` (macOS) or `.\scripts\run_emulator.ps1` (Windows)

Linking (patient to caregiver), recording checks and account deletion run
on Cloud Functions. If the functions are not deployed to the project the
app talks to, the linking screens show "not available right now".

Phone and Mac must be on the same Wi-Fi. Test account: `safa.khan@email.com` / `Test1234!`

## Run against the real Firebase project

    flutter run

Creates real accounts. Needs the rules, indexes and functions deployed to
`munji-dev` (me-central1, Doha): see `munji-backend2/README.md`.

## Build an APK for the hardware engineer

    flutter build apk --release

Output: `build/app/outputs/flutter-apk/app-release.apk`. Release builds always use the real project, never the emulator.

## Build on your own iPhone

The repo's bundle id is `co.munji.munjiApp` (the product's, the same as
Firebase) and it has no Apple team. To sign on your own iPhone:

1. `cp ios/Flutter/Local.xcconfig.example ios/Flutter/Local.xcconfig`
2. In `Local.xcconfig`, put your Apple team id and a bundle id your account
   can sign (for example `co.munji.munjiApp.dev`).
3. Build as usual: `flutter run`, or Xcode.

`Local.xcconfig` is never committed. Do not pick the team in Xcode's
Signing tab: Xcode writes it back into `project.pbxproj`. With your own
bundle id, sign-in and Firestore work (Firebase only logs a bundle id
warning). Push notifications on iPhone need the paid team and the
product's bundle id.

## Bench testing the patch

Device screen, once connected: "Live readings" (القراءات المباشرة). Turn off with `DeviceConfig.showLiveReadings` before patient release.

## Medicine reminders

The patient (Medicines tab) and linked caregivers (patient screen, Medicines)
manage the same list, `medAlarms` in Firestore. The reminder is a local
notification on the patient's phone; nothing is pushed from the server, and
the caregiver's phone never rings. Adding a medicine needs a connection and
the current `firestore.rules` deployed.

Known limits:

- If a caregiver adds or changes a medicine while the patient's app is fully
  closed (for example swiped away on iPhone), the reminder is not scheduled
  until the patient opens the app. Reminders already scheduled still arrive.
- iPhone holds 64 pending notifications per app. "Every day" uses one per
  medicine, chosen days use one per day. Past 64 the soonest are scheduled,
  the Medicines tab names the medicines left out, and opening the app
  schedules again.
- Android 14 and later: exact time needs the patient to allow "Alarms &
  reminders". Without it a reminder may be late.
- Arabic-Indic digits count as different: `أسبرين ١٠٠` and `أسبرين 100` are two
  medicines, the same as in `munji-backend2/src/alarms.js`.

`medKey` in `lib/services/med_alarms.dart` and in `alarms.js` must stay
identical.
