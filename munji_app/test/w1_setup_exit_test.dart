import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/screens/device_screen.dart';
import 'package:munji_app/services/account_service.dart';
import 'package:munji_app/widgets/delete_account_dialog.dart';

import 'support/w1_fakes.dart';

/// W1-W3: device setup has a way out (task W1, item 1).
void main() {
  late FakeAuth auth;
  late List<String> steps;
  late AccountService account;

  setUp(() async {
    await freshDevice();
    auth = FakeAuth(patientA);
    steps = [];
    account = AccountService(
      auth: auth,
      db: FakeFirebaseFirestore(),
      push: FakePush(),
      accountDelete: () async => steps.add('accountDelete'),
    );
  });

  // The setup screen as AuthGate shows it: the root route, under an auth
  // stream that shows sign-in once the user is null (as main.dart).
  Future<void> openSetup(WidgetTester w) async {
    phone(w);
    await w.pumpWidget(app(AuthRoot(
      auth: auth,
      signedIn: DeviceScreen(
        isArabic: true,
        mode: DeviceScreenMode.setup,
        account: account,
        deleteDialog: (a) => DeleteAccountDialog(
          isArabic: true,
          isPatient: true,
          service: a,
          stopMonitoring: () async => steps.add('stopMonitoring'),
          forgetDevice: () async => steps.add('forgetDevice'),
          restartMonitoring: (_) => steps.add('restartMonitoring'),
        ),
      ),
    )));
    await settle(w);
  }

  const backToSignIn = 'رجوع لصفحة الدخول';
  const deleteAndStart = 'حذف الحساب والبدء من جديد';
  const cancel = 'إلغاء';

  Future<void> tapBack(WidgetTester w) async {
    await w.tap(find.byIcon(Icons.arrow_back_ios_new_rounded));
    await settle(w);
  }

  void expectDialog() {
    expect(find.text('الخروج من الإعداد'), findsOneWidget);
    expect(find.text(backToSignIn), findsOneWidget);
    expect(find.text(deleteAndStart), findsOneWidget);
    expect(find.text(cancel), findsOneWidget);
  }

  testWidgets('W1 the back arrow: three buttons; Cancel stays, Back to sign in '
      'signs out once', (w) async {
    // Expected (before the first run): setup shows a back arrow. A tap opens
    // the dialog "الخروج من الإعداد" with the three buttons. Cancel: the
    // dialog closes, signOut was called 0 times, the setup screen is still
    // there. Again, then "رجوع لصفحة الدخول": signOut called exactly once,
    // the setup screen is gone and the sign-in stand-in shows.
    // Result: as expected, first run (26 Dec 2026).
    await openSetup(w);
    expect(find.byIcon(Icons.arrow_back_ios_new_rounded), findsOneWidget);
    await tapBack(w);
    expectDialog();

    await w.tap(find.text(cancel));
    await settle(w);
    expect(find.text(backToSignIn), findsNothing);
    expect(auth.signOuts, 0);
    expect(find.byType(DeviceScreen), findsOneWidget);
    expect(find.text('SIGN-IN'), findsNothing);

    await tapBack(w);
    await w.tap(find.text(backToSignIn));
    await settle(w);
    expect(auth.signOuts, 1);
    expect(find.byType(DeviceScreen), findsNothing);
    expect(find.text('SIGN-IN'), findsOneWidget);
    await endTest(w);
  });

  testWidgets('W2 Android back opens the same dialog; the app does not close',
      (w) async {
    // Expected (before the first run): handlePopRoute on setup answers
    // true (handled) and SystemNavigator.pop is not sent; the same
    // three-button dialog shows; signOut 0 times.
    // Result: as expected, first run (26 Dec 2026).
    final platform = <String>[];
    w.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform, (call) async {
      platform.add(call.method);
      return null;
    });
    addTearDown(() => w.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null));
    await openSetup(w);
    final handled = await w.binding.handlePopRoute();
    await settle(w);
    expect(handled, isTrue);
    expect(platform, isNot(contains('SystemNavigator.pop')));
    expectDialog();
    expect(auth.signOuts, 0);
    expect(find.byType(DeviceScreen), findsOneWidget);
    await endTest(w);
  });

  testWidgets('W3 Delete the account and start over: deleted, sign-in shows',
      (w) async {
    // Expected (before the first run): "حذف الحساب والبدء من جديد" opens
    // the delete dialog ("حذف الحساب؟", password field). With a password,
    // "حذف نهائي": the steps are stopMonitoring, accountDelete,
    // forgetDevice (no restartMonitoring); the account signs out once (as
    // in F7); the sign-in stand-in shows and setup is gone.
    // Result: as expected, first run (26 Dec 2026).
    await openSetup(w);
    await tapBack(w);
    await w.tap(find.text(deleteAndStart));
    await settle(w);
    expect(find.text('حذف الحساب؟'), findsOneWidget);
    await w.enterText(find.byType(TextField), 'password-1');
    await w.tap(find.text('حذف نهائي'));
    await settle(w);
    expect(steps, ['stopMonitoring', 'accountDelete', 'forgetDevice']);
    expect(auth.signOuts, 1);
    expect(find.text('SIGN-IN'), findsOneWidget);
    expect(find.byType(DeviceScreen), findsNothing);
    await endTest(w);
  });
}
