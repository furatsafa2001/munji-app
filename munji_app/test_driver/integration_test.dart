import 'package:integration_test/integration_test_driver.dart';

/// The host side of flutter drive for integration_test/ (the profile run in
/// integration_test/README.md): it waits for the phone's tests and reports
/// them.
Future<void> main() => integrationDriver();
