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

  `flutter doctor -v` must show "Android toolchain" with no error. The first
  build downloads what the app still needs (Gradle 9.3.1, the Android 36
  platform and NDK 28.2.13676358); that takes a while once.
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
export PHONE_DIR=/sdcard/Android/data/co.munji.munji_app/files
export OUT="$HOME/munji_device"
mkdir -p "$OUT/profile" "$OUT/debug"
FILES=(app_reference_golden.json app_reference_golden_v2.json quality_gate_golden.json quality_gate.tflite beat_segmenter_golden.json beat_segmenter.tflite shockable_net_golden.json shockable_net.tflite rhythm_net_golden.json rhythm_net.tflite vfvt_namer_golden.json vfvt_namer.json wide_baseline_golden.json wide_baseline.json wide_baseline.tflite template_comparator_golden.json template_comparator.json template_comparator.tflite)
```

If you open a new Terminal window later, run this block (and the one above
it) again.

## 4. The first run: it installs the app

The files go in the app's own folder, which exists once the app is
installed. This run builds and installs the app, then stops at the first
test, `every file is in MUNJI_DEVICE_DIR`, because the files are not there
yet. **That failure is expected.**

```sh
cd "$MUNJI_APP"
flutter drive --profile --keep-app-running --driver=test_driver/integration_test.dart --target=integration_test/device_golden_test.dart --dart-define=MUNJI_DEVICE_DIR=$PHONE_DIR
```

`--keep-app-running` is needed: without it, `flutter drive` uninstalls the
app at the end, and Android deletes the app's folder with it.

## 5. The files onto the phone (about 26 MB)

```sh
adb shell mkdir -p $PHONE_DIR
cd "$MUNJI_AI/exports"
for f in "${FILES[@]}"; do adb push "$f" "$PHONE_DIR/"; done
diff <(shasum -a 256 "${FILES[@]}" | awk '{print $1}') <(adb shell "cd $PHONE_DIR && sha256sum ${FILES[*]}" | awk '{print $1}') && echo "the 18 files are the same on the phone"
```

The last line must print `the 18 files are the same on the phone`.

## 6. The run (profile)

Profile is built like the release app (AOT), so the preparation's time is
close to what users get. Invoke's time is the same in any mode: it is
LiteRT's native code.

```sh
cd "$MUNJI_APP"
flutter drive --profile --keep-app-running --driver=test_driver/integration_test.dart --target=integration_test/device_golden_test.dart --dart-define=MUNJI_DEVICE_DIR=$PHONE_DIR 2>&1 | tee "$OUT/profile/run.log"
```

The end must say the tests passed. It takes a few minutes; the screen can
stay on the app's blank page.

## 7. The results off the phone

Before anything else, and before the app is uninstalled:

```sh
for f in port.json port_v2.json timing.json; do adb pull "$PHONE_DIR/$f" "$OUT/profile/"; done
ls -l "$OUT/profile"
```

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
on the phone:

```sh
cd "$MUNJI_APP"
flutter test integration_test/device_golden_test.dart --no-uninstall --dart-define=MUNJI_DEVICE_DIR=$PHONE_DIR 2>&1 | tee "$OUT/debug/run.log"
for f in port.json port_v2.json timing.json; do adb pull "$PHONE_DIR/$f" "$OUT/debug/"; done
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
- **`adb push` says "Permission denied"** (some phones do not let adb into
  `Android/data`). Use the app's inner folder instead. `run-as` works with a
  debug build only, so first install the debug build: run step 9's
  `flutter test` line once (it fails at the first test, as in step 4). Then:

  ```sh
  export PHONE_DIR=/data/user/0/co.munji.munji_app/files/golden
  adb shell run-as co.munji.munji_app mkdir -p files/golden
  cd "$MUNJI_AI/exports"
  for f in "${FILES[@]}"; do adb push "$f" /data/local/tmp/ && adb shell "cat /data/local/tmp/$f | run-as co.munji.munji_app sh -c 'cat > files/golden/$f'" && adb shell rm /data/local/tmp/$f; done
  diff <(shasum -a 256 "${FILES[@]}" | awk '{print $1}') <(adb shell "run-as co.munji.munji_app sh -c 'cd files/golden && sha256sum ${FILES[*]}'" | awk '{print $1}') && echo "the 18 files are the same on the phone"
  ```

  Then run step 9's `flutter test` line, and pull each result with:

  ```sh
  for f in port.json port_v2.json timing.json; do adb exec-out run-as co.munji.munji_app cat files/golden/$f > "$OUT/debug/$f"; done
  ```

- **A test times out.** Each test may take up to 30 minutes on the phone;
  send the log as it is.
