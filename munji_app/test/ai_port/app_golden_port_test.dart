import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'golden_v1_suite.dart';

/// The AI port against munji-ai's golden file: the patch's Bluetooth packets
/// of every case through the app's own parser, the AI path's filter, the
/// quality gate, the beat model, ShockableNet with the VF/VT namer, and
/// RhythmNet, and the answers written to port.json for munji-ai's checker.
/// Also the wide-baseline model and the template comparator, each on its
/// own golden file only (not on the cases yet).
///
///   flutter test test/ai_port/app_golden_port_test.dart
///
/// then, in munji-ai with its .venv active (-B: no .pyc written there):
///
///   python -B -m munji_ai.export.app_golden --check APP/build/ai_port/port.json --stages decoded filter gate patch_on beat rhythm shockable
///
/// (APP: this app's folder, munji_app.)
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
/// Stages so far: decoded, filter, gate, patch_on (tracker_template
/// included, 7-7b), beat, comparator, shockable, rhythm. In shockable, p_vt
/// is the VF/VT namer's where p reaches DecisionConfig.shockThreshold, as
/// the reference runs it, else null.
///
/// Expected (19 December 2026, 7-7b, written before the first run): every
/// case as before; tracker_template in 15 of the 17 records (not
/// cinc/a142s and cinc/a103l); the checker line above gives the
/// reference's answers on the stages it checks.
/// Result (19 December 2026, munji_ai 4da96f1, a macOS computer): every
/// case passed; tracker_template in 15 of 17 (none in cinc/a142s and
/// cinc/a103l); the checker line: 17 of 17 "same" on 7 of 14 stages
/// (PARTIAL). As expected.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized(); // rootBundle, for the model
  goldenV1Tests(GoldenV1Files.fromEnvironment(Platform.environment));
}
