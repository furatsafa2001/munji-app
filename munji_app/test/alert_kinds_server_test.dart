import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/l10n/alert_strings.dart';

/// The server's table of the kinds `alert_raise` takes, with their tiers.
/// The server takes the tier from there, not from the phone.
const _serverKinds = '../munji-backend2/functions/src/alertKinds.json';

/// The server's push texts (task 10, part 3).
const _serverPushTexts =
    '../munji-backend2/functions/src/alertPushTexts.json';

/// Shown on the patient's phone only: the outbox never sends them.
const _phoneOnly = {'poor_signal', 'small_signal'};

void main() {
  // A12. Expected: the same kinds with the same tiers, except poor_signal
  // and small_signal, which are in the app and not on the server.
  // Result: passed on the first run (24 December 2026).
  test('A12: the server takes every kind the app sends, with its tier', () {
    final server = (jsonDecode(File(_serverKinds).readAsStringSync()) as Map)
        .cast<String, String>();
    final app = {
      for (final e in alertKinds.entries)
        if (!_phoneOnly.contains(e.key)) e.key: e.value.tier.name,
    };

    expect(server, app);
    expect(alertKinds.keys.toSet().difference(server.keys.toSet()), _phoneOnly);
    expect(server['sos'], 'emergent');
  });

  // Task 10, part 3. Expected: every kind's push text on the server is the
  // app's caregiver text for it (the patient's where there is none), in
  // Arabic and English, so the push and the alert screen say the same.
  // Result: passed on the first run (26 December 2026).
  test('the server push texts are the app caregiver texts', () {
    final texts = (jsonDecode(File(_serverPushTexts).readAsStringSync())
        as Map)['kinds'] as Map;
    final server = (jsonDecode(File(_serverKinds).readAsStringSync()) as Map)
        .keys
        .toSet();
    expect(texts.keys.toSet(), server);
    for (final kind in server) {
      final k = alertKinds[kind]!;
      final t = (texts[kind] as Map).cast<String, String>();
      expect(t['ar'], k.caregiverAr ?? k.patientAr, reason: kind);
      expect(t['en'], k.caregiverEn ?? k.patientEn, reason: kind);
    }
  });
}
