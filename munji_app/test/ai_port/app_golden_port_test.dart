import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'golden_v1_suite.dart';

/// The AI port against munji-ai's golden file: the patch's Bluetooth packets
/// of every case through the app's own parser, the AI path's filter, the
/// quality gate, the beat model, ShockableNet with the VF/VT namer, and
/// RhythmNet, and the answers written to port.json for munji-ai's checker.
/// Also the wide-baseline model and the template comparator, each on its
/// own golden file; and each case through AiSignal (its samples with their
/// lead status, AiTimeline.push) with an AiCalls on it: patch-on, the
/// comparator, the SVT tracker, the rate rows and the decision layer's
/// calls (8-5).
///
///   flutter test test/ai_port/app_golden_port_test.dart
///
/// then, in munji-ai with its .venv active (-B: no .pyc written there):
///
///   python -B -m munji_ai.export.app_golden --check APP/build/ai_port/port.json
///
/// (APP: this app's folder, munji_app.) Every stage is checked (8-5).
///
/// MUNJI_GOLDEN       the golden file; read where it is, never copied here
///                    (default: munji-ai beside this repository's folder)
/// MUNJI_GATE_GOLDEN  the gate model's own golden file, beside the model
///                    (default: quality_gate_golden.json beside MUNJI_GOLDEN)
/// MUNJI_BEAT_GOLDEN  the beat model's own golden file, beside the model
///                    (default: beat_segmenter_golden.json beside MUNJI_GOLDEN)
/// MUNJI_SHOCK_GOLDEN ShockableNet's own golden file, beside the model
///                    (default: shockable_net_golden.json beside MUNJI_GOLDEN)
/// MUNJI_RHYTHM_GOLDEN RhythmNet's own golden file, beside the model
///                    (default: rhythm_net_golden.json beside MUNJI_GOLDEN)
/// MUNJI_VFVT_GOLDEN  the VF/VT namer's own golden file, beside its JSON
///                    (default: vfvt_namer_golden.json beside MUNJI_GOLDEN)
/// MUNJI_WIDE_GOLDEN  the wide-baseline model's own golden file, beside it
///                    (default: wide_baseline_golden.json beside MUNJI_GOLDEN)
/// MUNJI_COMPARATOR_GOLDEN the template comparator's own golden file,
///                    beside it (default: template_comparator_golden.json
///                    beside MUNJI_GOLDEN)
/// MUNJI_NUMPY_BLOCKS a folder with numpy's gate inputs (manifest.json,
///                    blocks_in.f64, blocks_out.f32) to check normalize
///                    against bit for bit; that test is skipped without it
/// MUNJI_CASES        case names, comma-separated (default: every case)
/// MUNJI_PORT_OUT     where port.json goes (default: build/ai_port/port.json)
///
/// Stages: decoded, filter, gate, patch_on (tracker_template included,
/// 7-7b), beat, comparator, shockable, rate (8-5), fast_narrow (8-5 in
/// version 1), rhythm, and the decision layer's (8-5): calls, alerts (t,
/// kind, severity, source and at), recordings and report. In shockable,
/// p_vt is the VF/VT namer's where p reaches DecisionConfig.shockThreshold,
/// as the reference runs it, else null.
///
/// Expected (19 December 2026, 7-7b, written before the first run): every
/// case as before; tracker_template in 15 of the 17 records (not
/// cinc/a142s and cinc/a103l); the checker line above gives the
/// reference's answers on the stages it checks.
/// Result (19 December 2026, munji_ai 4da96f1, a macOS computer): every
/// case passed; tracker_template in 15 of 17 (none in cinc/a142s and
/// cinc/a103l); the checker line: 17 of 17 "same" on 7 of 14 stages
/// (PARTIAL). As expected.
///
/// Expected (19 December 2026, 8-5, written before the first run): every
/// case passes, the stages before (decoded to rhythm) as before; fast_narrow
/// the golden's (synthetic/svt alert and report at 170.0, synthetic/
/// svt_jitter report at 177.5); rate the golden's in every row; 5,575 calls
/// (111 with held true), 14 alerts and 17 recordings: version 2's alerts for
/// the first 13 cases and the 4 real ones, but synthetic/lead_off (a lead
/// off on the samples that came, no gap) check_patch at 130 (at 134) and
/// 262 calls; report the same in 17 of 17; the checker line above, every
/// stage (no PARTIAL line): 17 of 17 "same", or "same within the
/// tolerances".
/// Result (19 December 2026, munji_ai 4da96f1, a macOS computer): every
/// case passed; fast_narrow the golden's (3 rows); 5,575 calls (111 with
/// held true), 14 alerts and 17 recordings, each case's alerts as the
/// table, synthetic/lead_off check_patch at 130.0 (at 134.0) and 262 calls;
/// report the same in 17 of 17; rate the golden's in every row (no usable
/// left out near the line; largest |mean - the golden's| 8.4e-8); the
/// checker line: 17 of 17 "same", no PARTIAL line. As expected. Time: 20 s
/// (21 s on a second run) on the test's clock, 21 s before 8-5.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized(); // rootBundle, for the model
  goldenV1Tests(GoldenV1Files.fromEnvironment(Platform.environment));
}
