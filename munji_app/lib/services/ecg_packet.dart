import 'dart:typed_data';

import 'device_config.dart';

/// One ECG packet, unpacked.
class EcgPacket {
  const EcgPacket({
    required this.sequence,
    required this.samples,
    required this.receivedAt,
  });

  /// Firmware's counter. Gaps mean packets were dropped over the air.
  final int sequence;

  /// Signed 16-bit samples, oldest first.
  final List<int> samples;

  final DateTime receivedAt;

  /// Unpack one ECG notification: uint16 sequence, then 8 int16 samples, as
  /// [DeviceConfig] lays them out. Null when it is shorter than
  /// [DeviceConfig.expectedPacketBytes]; bytes past that are not read.
  ///
  /// The app's one packet parser: RealMunjiDeviceService reads every
  /// notification through here, and so does the AI port's golden test.
  /// No Flutter or Bluetooth import, so a plain test can run it.
  static ({int sequence, List<int> samples})? unpack(List<int> bytes) {
    if (bytes.length < DeviceConfig.expectedPacketBytes) return null;

    final data = ByteData.sublistView(Uint8List.fromList(bytes));
    final endian = DeviceConfig.littleEndian ? Endian.little : Endian.big;

    final sequence = data.getUint16(0, endian);

    final samples = <int>[];
    for (var i = 0; i < DeviceConfig.samplesPerPacket; i++) {
      final offset =
          DeviceConfig.headerBytes + (i * DeviceConfig.bytesPerSample);
      samples.add(DeviceConfig.signedSamples
          ? data.getInt16(offset, endian)
          : data.getUint16(offset, endian));
    }
    return (sequence: sequence, samples: samples);
  }
}
