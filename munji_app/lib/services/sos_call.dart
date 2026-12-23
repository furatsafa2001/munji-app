import 'package:flutter/foundation.dart';
import 'package:url_launcher/url_launcher.dart';

/// The ambulance (Saudi Red Crescent). The only place this number is
/// written. Not the patient document's `emergencyNumber`.
const ambulanceNumber = '997';

/// Opens the phone's own call screen with the number filled in. False when
/// the phone cannot, so the screen can say so.
Future<bool> callAmbulance({Future<bool> Function(Uri)? launch}) async {
  try {
    return await (launch ?? launchUrl)(Uri(scheme: 'tel', path: ambulanceNumber));
  } catch (e) {
    debugPrint('[sos] call screen: $e');
    return false;
  }
}
