import 'package:flutter_test/flutter_test.dart' as flutter_test show test;
import 'package:flutter_test/flutter_test.dart' show Timeout;

/// How long each test of golden_v1_suite.dart and golden_v2_suite.dart may
/// take: package:test's default, 30 s, when null, as on the computer. The
/// phone run sets a longer one (integration_test/device_golden_test.dart):
/// flutter_test's group takes no timeout, and a case that takes 4 s on the
/// computer can take more than 30 s on a phone.
Timeout? goldenTestTimeout;

/// flutter_test's test, with [goldenTestTimeout]; the suites' every test.
void test(Object description, dynamic Function() body, {dynamic skip}) =>
    flutter_test.test(
      description,
      body,
      skip: skip,
      timeout: goldenTestTimeout,
    );
