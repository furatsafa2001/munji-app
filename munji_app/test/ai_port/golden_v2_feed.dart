import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/ai/ai_signal.dart';
import 'package:munji_app/ai/beat_windows.dart';
import 'package:munji_app/ai/packet_stream.dart';
import 'package:munji_app/ai/rate_rules.dart' show pyRoundTo;
import 'package:munji_app/services/device_config.dart';

// Feeding a case of munji-ai's app_reference_golden_v2.json to AiSignal,
// copied from golden_v2_suite.dart (its _Event, _eventOrder and _eventList,
// the event switch of each case's test, and the stand-in models of
// _leadOffCheck), which keeps them private. That file is not changed in
// this task, so they are copied here, not moved: a duplication for task 10
// to remove.
//
// One change: the sort key is rate_rules.dart's pyRoundTo(t, 9), Python's
// round(t, 9) itself, instead of a third copy of its rounding.

/// Models that read nothing and say nothing: the filtered signal does not
/// depend on them (golden_v2_suite.dart's _leadOffCheck).
final AiModels standInModels = (
  gate: (_) => 1.0,
  beat: (w) => Float32List(w.length * BeatPost.classes.length),
  shockable: (_) => 0.0,
  rhythm: (_) => Float32List(3),
  pVt: (_) => 0.5,
  wide: (_) => 0.0,
  comparator: (_) => 0.0,
);

/// One event of a case: its time on the phone's clock, its kind, its value,
/// and its place before sorting.
class GoldenEvent {
  GoldenEvent(this.t, this.kind, this.value, this.index);

  final double t;
  final String kind;
  final Object? value;
  final int index;
}

/// export/app_golden_v2.py EVENT_ORDER: at the same t a packet first, then
/// lead, status, disconnected, connected, clock.
const _eventOrder = {
  'packet': 0,
  'lead': 1,
  'status': 2,
  'disconnected': 3,
  'connected': 4,
  'clock': 5,
};

/// export/app_golden_v2.py event_list: the packets of each arrival run (one
/// every PERIOD_S from its t), then the other events as the file lists them,
/// sorted by (round(t, 9), EVENT_ORDER). Python's sort is stable and Dart's
/// is not, so the place before sorting breaks the last ties.
List<GoldenEvent> goldenEventList(
  Uint8List packets,
  List arrivals,
  List events,
) {
  final size = DeviceConfig.expectedPacketBytes;
  final out = <GoldenEvent>[];
  for (final a in arrivals.cast<List>()) {
    final first = a[0] as int, count = a[1] as int;
    final t0 = (a[2] as num).toDouble();
    for (var k = 0; k < count; k++) {
      final i = first + k;
      out.add(
        GoldenEvent(
          t0 + k * PacketStream.periodS,
          'packet',
          Uint8List.sublistView(packets, i * size, (i + 1) * size),
          out.length,
        ),
      );
    }
  }
  for (final e in events.cast<List>()) {
    out.add(
      GoldenEvent((e[0] as num).toDouble(), e[1] as String, e[2], out.length),
    );
  }
  final key = [for (final e in out) pyRoundTo(e.t, 9)];
  out.sort((a, b) {
    var c = key[a.index].compareTo(key[b.index]);
    if (c != 0) return c;
    c = _eventOrder[a.kind]! - _eventOrder[b.kind]!;
    return c != 0 ? c : a.index - b.index;
  });
  return out;
}

/// Each event to [sig]'s timeline, in order, as golden_v2_suite.dart feeds
/// a case; how many packets the timeline refused.
int feedEvents(AiSignal sig, List<GoldenEvent> events) {
  final tl = sig.timeline;
  var refused = 0;
  for (final e in events) {
    switch (e.kind) {
      case 'packet':
        try {
          tl.packet(e.value as Uint8List, e.t);
        } on ArgumentError {
          refused++;
        }
      case 'lead':
        tl.lead(e.value as int, e.t);
      case 'status':
        tl.status(e.value as int, e.t);
      case 'connected':
        tl.connected(e.t);
      case 'disconnected':
        tl.disconnected(e.t);
      case 'clock':
        tl.clock(e.t);
      default:
        fail('event ${e.kind}');
    }
  }
  return refused;
}
