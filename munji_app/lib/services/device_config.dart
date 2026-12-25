/// Everything the Munji firmware team told us, in one place.
///
/// Values confirmed with the hardware engineer. [RealMunjiDeviceService]
/// reads only from here — nothing else in the app changes when the firmware
/// evolves.
class DeviceConfig {
  DeviceConfig._();

  // ── 1. Finding the device ────────────────────────────────────────────────

  /// Devices advertise as MUNJI-XXXX, where XXXX comes from the ESP32-S3's
  /// hardware ID. Matching the prefix finds any Munji device.
  static const String namePrefix = 'MUNJI';

  // ── 2. The Munji GATT service ────────────────────────────────────────────

  static const String serviceUuid = '9f6b0001-7c8a-4f2b-a6d1-6c9e4a2f1000';

  /// Raw ECG stream. Notify, 18-byte packets.
  static const String ecgCharacteristicUuid =
      '9f6b0002-7c8a-4f2b-a6d1-6c9e4a2f1000';

  /// Electrode contact, 4 bytes. Byte 0 holds the flags (1 = detached):
  ///   bit 0  P electrode
  ///   bit 1  N electrode
  ///   bit 2  reference electrode
  ///   bit 3  any electrode
  /// Bytes 1–3 are the chip's raw status, kept for debugging.
  ///
  /// Firmware 2026-11-02 sends this on every lead-check cycle, at once when
  /// an electrode comes off while streaming, and every 2 seconds while
  /// streaming as a keep-alive. Not sent while charging (no measurement).
  static const String leadOffCharacteristicUuid =
      '9f6b0003-7c8a-4f2b-a6d1-6c9e4a2f1000';

  static const int leadOffP = 0x01;
  static const int leadOffN = 0x02;
  static const int leadOffRef = 0x04;
  static const int leadOffAny = 0x08;

  /// Heart data from the MAX30003 R-to-R detector, sent on each detected
  /// beat. 6 bytes, little-endian:
  ///   [0..1]  BPM x 10, uint16
  ///   [2..3]  RR interval in ms, uint16
  ///   [4..5]  RMSSD x 10, uint16 (0 until three beats are seen)
  ///
  /// The firmware ignores RR outside 250–2000 ms, so a rate below 30 never
  /// arrives here. That is fine for display; alert rules for severe
  /// bradycardia and pauses must work from the ECG itself (month 3).
  static const String heartCharacteristicUuid =
      '9f6b0004-7c8a-4f2b-a6d1-6c9e4a2f1000';

  static const int heartPacketBytes = 6;

  /// With no beat for this long, the app shows "no reading" rather than the
  /// last value.
  static const Duration heartStaleAfter = Duration(seconds: 5);

  /// How long after connecting before HRV is shown. The firmware computes
  /// RMSSD over its own short window and the first values after a link
  /// comes up are dominated by noise.
  static const Duration hrvWarmUp = Duration(minutes: 1);

  /// How often the patient's phone publishes the latest heart rate and HRV
  /// to `device/current` while the patch is connected. This is what the
  /// caregiver sees, so it bounds how stale their view can be.
  static const Duration liveWriteEvery = Duration(seconds: 5);

  /// A heart-rate change at least this big is published at once rather
  /// than at the next [liveWriteEvery]. So is anything that changes what
  /// the caregiver should do: link up or down, electrode off, charging,
  /// battery low, a reading appearing or disappearing.
  static const double hrJumpBpm = 10;

  /// Battery at or below this is "low" everywhere in the app.
  static const int batteryLow = 20;

  /// Never publish more often than this, however much changes.
  static const Duration minWriteGap = Duration(seconds: 1);

  // ── 3. Standard BLE services ─────────────────────────────────────────────

  /// Battery Service 0x180F → Battery Level 0x2A19.
  static const String batteryCharacteristicUuid =
      '00002a19-0000-1000-8000-00805f9b34fb';

  /// Device status (firmware 2026-11-01), in the Munji service. Read +
  /// notify, 1 byte of flags:
  ///   bit 0  USB connected (on the charger)
  ///   bit 1  battery full
  ///   bit 2  shutting down
  ///   bit 3  stabilizing: electrodes on, waiting [stabilizeSeconds]
  ///          before sending any ECG (firmware 2026-11-02)
  ///   bit 4  streaming ECG
  /// The firmware re-sends this every 2 seconds in every state.
  /// While on USB the firmware stops the ECG on purpose (electrical safety:
  /// nothing wired to mains may measure a person), so "charging" means
  /// "not monitoring", not "bad signal".
  static const String chargingCharacteristicUuid =
      '9F6B0005-7C8A-4F2B-A6D1-6C9E4A2F1000';
  /// How long the firmware waits after the electrodes go on before it sends
  /// ECG, so skin contact and filters settle (STABILIZE_MS). Used only for
  /// the countdown on screen; the firmware decides when streaming starts.
  static const int stabilizeSeconds = 30;

  /// Device Information 0x180A → Serial Number 0x2A25.
  /// The stable per-device ID we store against the patient.
  static const String serialNumberCharacteristicUuid =
      '00002a25-0000-1000-8000-00805f9b34fb';

  /// Device Information 0x180A → Firmware Revision 0x2A26.
  /// Stored so a future bug can be traced to the firmware that produced it.
  static const String firmwareRevisionCharacteristicUuid =
      '00002a26-0000-1000-8000-00805f9b34fb';

  // ── 4. ECG packet layout ─────────────────────────────────────────────────
  //
  //   [0..1]   sequence number, uint16
  //   [2..17]  8 samples, int16 each
  //   total    18 bytes, ~31.25 packets per second

  /// Bytes before the first sample. Skipping these matters: read them as a
  /// sample and every packet opens with a spike that is not in the signal.
  static const int headerBytes = 2;

  static const int bytesPerSample = 2;
  static const int samplesPerPacket = 8;
  static const bool littleEndian = true;
  static const int sampleRateHz = 250;

  /// The patch's own filter band, as printed on the recording PDF: the
  /// MAX30003's digital high-pass at 0.5 Hz and its 40 Hz low-pass
  /// (CNFG_ECG 0x405000). The app stores the samples as they arrive.
  ///
  /// When the firmware turns the digital high-pass off, this label and a
  /// display filter for the PDF change together (a later task).
  static const String filterBandLabel = '0.5-40 Hz';

  /// Samples are signed. Reading them unsigned turns the negative half of the
  /// waveform into very large positive numbers.
  static const bool signedSamples = true;

  /// Microvolts per sample unit. MAX30003 at gain 20 V/V, VREF 1000 mV,
  /// 18-bit result shifted right by 2 in firmware:
  ///   1000 / (2^17 x 20) x 4 = 0.0015258789 mV = 1.5258789 uV
  /// Written into every recording's header, so a later gain change cannot
  /// corrupt older recordings.
  static const double uvPerLsb = 1.5258789;

  // ── 5. Pairing ───────────────────────────────────────────────────────────

  /// No PIN in the current firmware. Bonding may be added later.
  static const bool requiresBonding = false;

  // ── 6. Bench testing ─────────────────────────────────────────────────────

  /// Shows the "Live readings" link on the device screen once connected.
  /// It opens an engineer view of the raw stream (waveform, beats, HRV,
  /// electrodes, battery, packet loss, and the link numbers of BleBench).
  /// Off in every build unless it is built with
  /// --dart-define=MUNJI_BENCH=true, so no patient build can show it.
  static const bool showLiveReadings = bool.fromEnvironment('MUNJI_BENCH');

  // ── Derived ──────────────────────────────────────────────────────────────

  static bool get isConfigured =>
      namePrefix.isNotEmpty &&
      serviceUuid.isNotEmpty &&
      ecgCharacteristicUuid.isNotEmpty;

  static int get expectedPacketBytes =>
      headerBytes + (samplesPerPacket * bytesPerSample);
}
