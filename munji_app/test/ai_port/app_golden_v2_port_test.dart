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
///   python -B -m munji_ai.export.app_golden_v2 --check APP/build/ai_port/port_v2.json --stages decoded filter gate beat shockable rhythm
///
/// (APP: this app's folder, munji_app.)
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
/// Stages so far: decoded, filter, gate, beat, shockable, rhythm. A block or
/// window with a sample missing runs no model and gives a no_data row.
/// Also here: munji-ai's tests/test_ble_stream.py, check by check, on the
/// app's PacketStream, and mark_lead_off's check on AiSignal.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized(); // rootBundle, for the models
  goldenV2Tests(GoldenV2Files.fromEnvironment(Platform.environment));
}
