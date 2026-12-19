import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/ai_port/ai_service_suite.dart';
import '../test/ai_port/golden_test_timeout.dart' show goldenTestTimeout;

/// L3 on a phone, no patch: the AI service (AiService) with the phone's
/// isolates, LiteRT and timers. Steps: integration_test/README.md, "The AI
/// service on the phone (L3)".
///
/// MUNJI_DEVICE_DIR (a --dart-define) the folder on the phone with munji-ai's
/// app_reference_golden_v2.json; ai_service.json is written there.
///
/// Expected (19 December 2026, L3, written before the first run):
///
/// F1. C on the phone (ai_service_suite.dart's serviceCaseTests, as the
///   computer's test/ai_port/ai_service_port_test.dart): the 26 cases
///   through AiService with the injected clock, every output equal to the
///   phone's own AiSession run of the same events; 25 alerts, 26 strips,
///   21 periodic reports and 778 health. ai_service.json the same as the
///   computer's build/ai_port/ai_service.json: the same 25 alerts with
///   their t and at, and the same final reports.
/// F2. Real time (realTimeTest): synthetic/vf through AiService with the
///   real Stopwatch and timers, a timer feeding each event at its golden
///   arrival time from the start (about 5 minutes): one VF/VT alert, its t
///   132.5 s as on the computer, and its serviceT within 1 s of 136.5 s
///   (its at on the computer: the phone's own timing); 30 health outputs;
///   no AiSessionFailed; its strip, complete. Printed: the time from each
///   batch sent to its ack, median and p95.
///
/// Result (19 December 2026, a Samsung SM-S938N, Android 16, arm64-v8a,
/// profile; munji-app 4be5d62, munji_ai 4da96f1): as expected, every test
/// passed, in 5 min 52 s (flutter drive counts +32: the 29 tests and the 3
/// setUpAll and tearDownAll). F1: 25 alerts, 26 strips, 21 periodic
/// reports and 778 health; each alert's serviceT the t of the event that
/// made it, to the float (2.8e-14 s); ai_service.json the computer's byte
/// for byte (cmp). F2: 9,528 events in 300.108 s, the feed at most 5.8 ms
/// late; one VF/VT alert, t 132.5 s, at 136.5 s, serviceT 136.512 s; its
/// strip complete; 30 health; no AiSessionFailed; 1,352 batches, sent to
/// acked median 0.55 ms, p95 27.86 ms, max 98.30 ms (the computer's dry run
/// before it: serviceT 136.515 s, median 0.30 ms, p95 9.53 ms).
const String deviceDir = String.fromEnvironment('MUNJI_DEVICE_DIR');

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  final golden = File('$deviceDir/app_reference_golden_v2.json');
  final out = File('$deviceDir/ai_service.json');
  // An earlier run's answers must never be read as this run's.
  if (deviceDir.isNotEmpty && out.existsSync()) out.deleteSync();

  // A run without the file fails here; it is never a pass with tests
  // skipped.
  test('the golden file is in MUNJI_DEVICE_DIR', () {
    expect(deviceDir, isNotEmpty, reason: 'no --dart-define=MUNJI_DEVICE_DIR');
    expect(golden.existsSync(), isTrue, reason: 'not in $deviceDir');
  });
  if (deviceDir.isEmpty || !golden.existsSync()) return;

  // a case may take longer on a phone than package:test's 30 s
  goldenTestTimeout = const Timeout(Duration(minutes: 30));
  final g = jsonDecode(golden.readAsStringSync()) as Map;
  group('F1. C on the phone', () => serviceCaseTests(g, out));
  realTimeTest(g);
}
