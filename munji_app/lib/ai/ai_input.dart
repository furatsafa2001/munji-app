import 'dart:typed_data';

import '../services/device_config.dart';
import '../services/ecg_packet.dart';

/// The AI path's input: the patch's ECG packets as samples in mV, in the
/// order they came, numbered from 0. A sample's number is its time
/// (sample / [DeviceConfig.sampleRateHz] s from the first); neither
/// [EcgPacket.receivedAt] nor the sequence number, which wraps from 65535
/// to 0, is ever read as time.
///
/// Missing samples are never filled. CaptureBuffer holds the last sample
/// over a gap for the 30-second recording, which is for display only; on
/// the AI path a flat line would read as a pause. The rule for a gap is
/// decided (app_reference.py, "Gaps and new measurements"; in Dart
/// lib/ai/ai_timeline.dart): missing samples keep their place on the
/// timeline and are never filled, the filter starts again after a gap, a
/// block or window with a sample missing runs no model, and the numbering
/// goes on. AiInput is version 1's way in, with no gap: here a gap is
/// only counted ([gaps]) and the samples after it are numbered on from
/// the ones before it.
///
/// The Python reference: munji_ai/inference/ble_packets.py (to_mv) and the
/// golden file's "decoded" stage (exports/app_reference_golden.json).
class AiInput {
  AiInput(this.onSamples);

  /// Called once a packet with its samples: [first] is the number of the
  /// first of them, [mv] the samples in mV.
  final void Function(int first, Float64List mv) onSamples;

  /// mV per count. In parentheses on purpose: 1.5258789 / 1000 is the
  /// double 0.0015258789 itself, the reference's scale, so count x this
  /// is the reference's value to the last bit. count * uvPerLsb / 1000
  /// rounds twice and differs in the last digits for about a quarter of
  /// the int16 values.
  static const double mvPerCount = DeviceConfig.uvPerLsb / 1000;

  int _count = 0;
  int? _lastSequence;
  int _gaps = 0;

  /// Samples taken so far; the next one's number.
  int get count => _count;

  /// Packets whose sequence number was not one more than the last one's
  /// (65535 then 0 is one more). Counted only: see the class comment.
  int get gaps => _gaps;

  void add(EcgPacket packet) {
    final last = _lastSequence;
    if (last != null && packet.sequence != ((last + 1) & 0xFFFF)) _gaps++;
    _lastSequence = packet.sequence;

    final mv = Float64List(packet.samples.length);
    for (var i = 0; i < mv.length; i++) {
      mv[i] = packet.samples[i] * mvPerCount;
    }
    final first = _count;
    _count += mv.length;
    onSamples(first, mv);
  }
}
