# The golden files on an Android phone

`device_golden_test.dart` runs on the phone the same tests the computer runs in
`test/ai_port/app_golden_port_test.dart` and `app_golden_v2_port_test.dart`
(the same code, from `test/ai_port/golden_v1_suite.dart` and
`golden_v2_suite.dart`), on the phone's LiteRT and CPU. It writes:

- `port.json` (version 1) and `port_v2.json` (version 2), for munji-ai's two
  checks;
- `timing.json`: for each model, the median and p95 per window of invoke
  alone and of the whole step (the preparation and the model), in ms.

The data are the golden files' own: public and made-up signals, no patch.

The steps are for a Mac, in order. Every command is ready to copy. Commands
in one block go in the same Terminal window, one after the other.

## 1. What the Mac needs

- Flutter 3.47.0 and the Android SDK (Android Studio installs it, with
  `adb`). Check:

  ```sh
  flutter --version
  flutter doctor -v
  adb version
  ```

  `flutter doctor -v` must show "Android toolchain" with no error but one:
  with the command-line tools 24.0 or later, "Android license status
  unknown" can stay after the licences are accepted; the build still works.
- The SDK packages the build needs:
  - the Android 34, 35 and 36 platforms (the app builds against 36;
    `firebase_*` and `printing` against 34, `permission_handler_android`
    against 35);
  - build-tools 36.0.0 (Android Gradle Plugin 9.1.0's);
  - NDK 28.2.13676358;
  - CMake 3.22.1 (for `flutter_litert`'s native code).

  The first build downloads the missing ones, and Gradle 9.3.1; that takes
  a while once. On a slow network those downloads can come out cut, and the
  build stops ("Failed to connect to remote repository", "Archive is not a
  ZIP archive"). Installing them first avoids that (`ANDROID_HOME` is the
  SDK's folder, `$HOME/Library/Android/sdk` by default):

  ```sh
  sdkmanager --sdk_root="$ANDROID_HOME" "platforms;android-34" "platforms;android-35" "platforms;android-36" "build-tools;36.0.0" "ndk;28.2.13676358" "cmake;3.22.1"
  ```

  A download cut there stops with "Error reading Zip content"; run the line
  again.
- munji-ai at commit 3fceb0d or later, with its `.venv` ready.
- munji-app on the branch with this folder.

## 2. USB debugging on the phone

1. Settings > About phone: tap "Build number" 7 times, until it says you
   are a developer.
2. Settings > System > Developer options: turn on "USB debugging" (on some
   phones also "Install via USB").
3. Connect the phone by USB. On the phone, allow USB debugging for this
   Mac.
4. Check that the Mac sees it (the line must end in `device`, not
   `unauthorized`):

   ```sh
   adb devices
   ```

## 3. The folders

In Terminal, go to munji-ai's folder, then:

```sh
export MUNJI_AI="$PWD"
git -C "$MUNJI_AI" log -1 --format='%h %s'
```

Go to munji-app's `munji_app` folder, then:

```sh
export MUNJI_APP="$PWD"
export PHONE_DIR=/data/user/0/co.munji.munji_app/files/golden
export OUT="$HOME/munji_device"
mkdir -p "$OUT/profile" "$OUT/debug"
FILES=(app_reference_golden.json app_reference_golden_v2.json quality_gate_golden.json quality_gate.tflite beat_segmenter_golden.json beat_segmenter.tflite shockable_net_golden.json shockable_net.tflite rhythm_net_golden.json rhythm_net.tflite vfvt_namer_golden.json vfvt_namer.json wide_baseline_golden.json wide_baseline.json wide_baseline.tflite template_comparator_golden.json template_comparator.json template_comparator.tflite)
```

If you open a new Terminal window later, run this block (and the one above
it) again.

## 4. The first run: it installs the app

The files go in the app's inner folder, which `adb` reaches through
`run-as` once the app is installed. This run builds and installs the app,
then stops at the first test, `every file is in MUNJI_DEVICE_DIR`, because
the files are not there yet. **That failure is expected.**

```sh
cd "$MUNJI_APP"
flutter drive --profile --keep-app-running --driver=test_driver/integration_test.dart --target=integration_test/device_golden_test.dart --dart-define=MUNJI_DEVICE_DIR=$PHONE_DIR
```

The app's own lines (`I/flutter (...)`) end with `Some tests failed.`. The
driver's last line still says `All tests passed.`: it says that whatever
the tests in the app did, so read the `I/flutter` lines.

`--keep-app-running` is needed: without it, `flutter drive` uninstalls the
app at the end, and Android deletes the app's folder with it.

## 5. The files onto the phone (about 26 MB)

```sh
adb shell run-as co.munji.munji_app mkdir -p files/golden
cd "$MUNJI_AI/exports"
for f in "${FILES[@]}"; do adb push "$f" /data/local/tmp/ && adb shell "cat /data/local/tmp/$f | run-as co.munji.munji_app sh -c 'cat > files/golden/$f'" && adb shell rm /data/local/tmp/$f; done
diff <(shasum -a 256 "${FILES[@]}" | awk '{print $1}') <(adb shell "run-as co.munji.munji_app sh -c 'cd files/golden && sha256sum ${FILES[*]}'" | awk '{print $1}') && echo "the 18 files are the same on the phone"
```

The last line must print `the 18 files are the same on the phone`.

`run-as` starts in the app's inner folder, so `files/golden` there is
`$PHONE_DIR`. It works with the profile build: Flutter makes profile from
the debug build type, so the app is debuggable.

Not `/sdcard/Android/data/co.munji.munji_app/files`: the app never asks
Android for that folder, so it may not exist. If `adb` makes it, the folder
belongs to `adb`'s user, the push and the check above still pass, and the
app cannot read the files: the run stops at the first test as in step 4.

## 6. The run (profile)

Profile is built like the release app (AOT), so the preparation's time is
close to what users get. Invoke's time is the same in any mode: it is
LiteRT's native code.

```sh
cd "$MUNJI_APP"
flutter drive --profile --keep-app-running --driver=test_driver/integration_test.dart --target=integration_test/device_golden_test.dart --dart-define=MUNJI_DEVICE_DIR=$PHONE_DIR 2>&1 | tee "$OUT/profile/run.log"
```

The app's last `I/flutter` line must say `All tests passed!`, with no
failure count (no `-1`), as in `+95 ~1: All tests passed!`; the driver's
`All tests passed.` after it is not enough (step 4). It takes a few
minutes; the screen can stay on the app's blank page.

## 7. The results off the phone

Before anything else, and before the app is uninstalled:

```sh
for f in port.json port_v2.json timing.json; do adb exec-out run-as co.munji.munji_app cat files/golden/$f > "$OUT/profile/$f"; done
ls -l "$OUT/profile"
```

None of the three may be 0 bytes: a file the run did not write comes out
empty.

## 8. munji-ai's two checks

```sh
cd "$MUNJI_AI"
source .venv/bin/activate
python -B -m munji_ai.export.app_golden --check "$OUT/profile/port.json" --stages decoded filter gate beat rhythm shockable 2>&1 | tee "$OUT/profile/check_v1.log"
python -B -m munji_ai.export.app_golden_v2 --check "$OUT/profile/port_v2.json" --stages decoded filter gate beat shockable rhythm 2>&1 | tee "$OUT/profile/check_v2.log"
```

Expected: version 1 has 17 of 17 cases `same`, version 2 has 26 of 26
`same`, and each ends with "the port gives the reference's answers on the
stages checked only (PARTIAL)". A difference is a result to send, not
something to fix.

## 9. Also in debug (if there is time)

The same tests through `flutter test` (debug only). The preparation is
slower in debug (JIT, asserts on); invoke is not. Run with the same files
on the phone (the debug build goes over the profile one with the same key,
so the inner folder stays):

```sh
cd "$MUNJI_APP"
flutter test integration_test/device_golden_test.dart --no-uninstall --dart-define=MUNJI_DEVICE_DIR=$PHONE_DIR 2>&1 | tee "$OUT/debug/run.log"
for f in port.json port_v2.json timing.json; do adb exec-out run-as co.munji.munji_app cat files/golden/$f > "$OUT/debug/$f"; done
ls -l "$OUT/debug"
```

Expected end: `+90 ~1: All tests passed!` (the skip is the numpy blocks
test, which needs files that only exist on the computer). Then step 8 again
with `$OUT/debug` in place of `$OUT/profile`.

## 10. What to send

```sh
flutter --version > "$OUT/versions.txt"
git -C "$MUNJI_AI" log -1 --format='munji-ai %h' >> "$OUT/versions.txt"
git -C "$MUNJI_APP" log -1 --format='munji-app %h' >> "$OUT/versions.txt"
adb shell getprop ro.product.model >> "$OUT/versions.txt"
adb shell getprop ro.build.version.release >> "$OUT/versions.txt"
adb shell getprop ro.product.cpu.abi >> "$OUT/versions.txt"
```

Send the whole `munji_device` folder in your home folder: `versions.txt`,
and for each mode `run.log`, `port.json`, `port_v2.json`, `timing.json`,
`check_v1.log` and `check_v2.log`.

## If something goes wrong

- **"Uninstalling old version..." in a run's output.** The app on the phone
  had another signing key (one from a store, say), so Flutter removed it,
  and the folder with it. Push the files again (step 5) and run again.
- **`run-as` says "unknown package" or "package not debuggable".** The app
  from step 4 is not on the phone, or a store build took its place. Run
  step 4 again, then step 5.
- **The first test fails with every file listed as not in the folder,
  though step 5 printed `the 18 files are the same on the phone`.** Check
  that `PHONE_DIR` is the inner folder of step 3, not one under
  `/sdcard/Android/data` (step 5 says why).
- **A test times out.** Each test may take up to 30 minutes on the phone;
  send the log as it is.

## The AI service on the phone (L3)

`ai_service_device_test.dart` runs the AI service (`AiService`) on the
phone, with no patch: the golden file's 26 cases through it with the
test's clock (the same test as the computer's
`test/ai_port/ai_service_port_test.dart`), then synthetic/vf in real time
(about 5 minutes). It needs only `app_reference_golden_v2.json` in the
phone's folder; the models are the app's own. It writes
`ai_service.json` there: each case's alerts and final report, to compare
with the computer's.

Steps 1 to 3 above first (the Mac, USB debugging, the folders).

1. The computer's run, which writes `build/ai_port/ai_service.json`:

   ```sh
   cd "$MUNJI_APP"
   flutter test test/ai_port/ai_service_port_test.dart
   ```

   Its last line must say `+29: All tests passed!`.

2. Check that the golden file is on the phone (it is, if step 5 was done
   and the app was not uninstalled since):

   ```sh
   adb shell run-as co.munji.munji_app ls -l files/golden/app_reference_golden_v2.json
   ```

   If it says "No such file", push it:

   ```sh
   adb shell run-as co.munji.munji_app mkdir -p files/golden
   cd "$MUNJI_AI/exports"
   adb push app_reference_golden_v2.json /data/local/tmp/ && adb shell "cat /data/local/tmp/app_reference_golden_v2.json | run-as co.munji.munji_app sh -c 'cat > files/golden/app_reference_golden_v2.json'" && adb shell rm /data/local/tmp/app_reference_golden_v2.json
   ```

   If it says "unknown package" or "not debuggable", the app is not
   installed: run step 3 below once (it installs the app and stops at the
   first test, `the golden file is in MUNJI_DEVICE_DIR`, as in step 4),
   then push the file as above.

3. Keep the screen on while the phone is on USB, then run (profile, about
   10 minutes; leave the phone on the app's page, unlocked):

   ```sh
   adb shell svc power stayon usb
   mkdir -p "$OUT/l3"
   cd "$MUNJI_APP"
   flutter drive --profile --keep-app-running --driver=test_driver/integration_test.dart --target=integration_test/ai_service_device_test.dart --dart-define=MUNJI_DEVICE_DIR=$PHONE_DIR 2>&1 | tee "$OUT/l3/run.log"
   ```

   The app's last `I/flutter` line must say `+32: All tests passed!`, with
   no failure count (step 4 says why the driver's line is not enough).
   `flutter drive` counts 32: the 29 tests and the 3 `setUpAll` and
   `tearDownAll`.

4. The results off the phone, compared with the computer's, then the
   screen setting back:

   ```sh
   adb exec-out run-as co.munji.munji_app cat files/golden/ai_service.json > "$OUT/l3/ai_service.json"
   ls -l "$OUT/l3"
   cmp "$OUT/l3/ai_service.json" "$MUNJI_APP/build/ai_port/ai_service.json" && echo "the phone's alerts and final reports are the computer's"
   grep -E "C: |F2: " "$OUT/l3/run.log"
   adb shell svc power stayon false
   ```

   `ai_service.json` may not be 0 bytes. The `cmp` line must print `the
   phone's alerts and final reports are the computer's`; if it says the
   files differ, send both.

5. Send the `l3` folder in `munji_device` (`run.log` and
   `ai_service.json`), with the lines step 4 printed.
