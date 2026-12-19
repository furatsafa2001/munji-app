import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'golden_v2_suite.dart';

/// The AI port against munji-ai's golden file version 2: the patch's
/// Bluetooth as the app receives it (packets, status, lead, the link and the
/// app's timer, on the phone's clock, gaps included) through the app's
/// PacketStream, AiTimeline and AiSignal (the filter, the gate, the beat
/// model, ShockableNet with the VF/VT namer, and RhythmNet, the models from
/// the app's assets), and the answers written to port_v2.json for
/// munji-ai's checker.
///
///   flutter test test/ai_port/app_golden_v2_port_test.dart
///
/// then, in munji-ai with its .venv active (-B: no .pyc written there):
///
///   python -B -m munji_ai.export.app_golden_v2 --check APP/build/ai_port/port_v2.json
///
/// (APP: this app's folder, munji_app.) Every stage is checked (8-5).
///
/// MUNJI_GOLDEN_V2  the golden file version 2; read where it is, never
///                  copied here (default: munji-ai beside this repository's
///                  folder)
/// MUNJI_CASES      case names, comma-separated (default: every case)
/// MUNJI_PORT_OUT   where port_v2.json goes (default:
///                  build/ai_port/port_v2.json)
/// MUNJI_EVENTS_OUT where to write each case's events in the order they were
///                  fed ([t, kind]), to check against munji-ai's event_list
///                  (not written without it)
///
/// Stages: decoded, filter, gate, patch_on (tracker_template included,
/// 7-7b), beat, comparator, shockable, rate (8-5), fast_narrow (the SVT
/// tracker's alert and report events, 7-7b), rhythm, and the decision
/// layer's (8-5, AiCalls on the AiSignal): calls, alerts (with the app's
/// time, at), recordings and report. A block or window with a sample
/// missing runs no model and gives a no_data row.
/// Also here: munji-ai's tests/test_ble_stream.py, check by check, on the
/// app's PacketStream, and mark_lead_off's check on AiSignal.
///
/// Expected (19 December 2026, 7-7b, written before the first run): every
/// case as before; tracker_template in the patch_on records (28 of 31);
/// the fast_narrow stage the golden's, 3 rows (synthetic/svt alert and
/// report at 170.0, synthetic/svt_jitter report at 177.5); the checker
/// line above gives the reference's answers on the stages it checks.
/// Result (19 December 2026, munji_ai 4da96f1, a macOS computer): every
/// case passed; patch_on 31 records, 28 with tracker_template; fast_narrow
/// 3 rows (synthetic/svt 2, synthetic/svt_jitter 1), the golden's; the
/// checker line: 26 of 26 "same" on 8 of 14 stages (PARTIAL). As expected.
///
/// Expected (19 December 2026, 8-5, written before the first run): every
/// case passes, the stages before (decoded to rhythm, fast_narrow) as
/// before and rate the golden's in every row; 8,526 calls (119 with held
/// true): on_shockable 3,092, on_rate 2,728, on_beat_check 778, on_beats
/// 752, on_template_beats 601, on_rhythm 490, on_patch_template 28,
/// set_baseline 28, flush 26, on_fast_narrow 3; 25 alerts and 26
/// recordings, each case's as golden_v2_suite.dart's table (8-5 A); report
/// the same in 26 of 26; the checker line above, every stage (no PARTIAL
/// line): 26 of 26 "same", or "same within the tolerances".
/// Result (19 December 2026, munji_ai 4da96f1, a macOS computer): every
/// case passed; 8,526 calls (119 with held true), by name as expected; 25
/// alerts and 26 recordings, each case's as the table; report the same in
/// 26 of 26; rate the golden's in every row (no usable left out near the
/// line; largest |mean - the golden's| 2.5e-7); the checker line: 26 of 26
/// "same", no PARTIAL line. As expected. Time: 16 s (17 s on a second run)
/// on the test's clock, 16 s before 8-5.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized(); // rootBundle, for the models
  goldenV2Tests(GoldenV2Files.fromEnvironment(Platform.environment));
}
