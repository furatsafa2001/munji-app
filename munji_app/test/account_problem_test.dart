// An account without a profile (dec27, part 2): the app asks accountResume
// whether a deletion stopped half way.
//
// Above each test: what it should do, written before the first run. Below
// the expectation: what the run gave.
//
// 29 Dec 2026, on b04fb00 (W1): the screen deletes with W1's
// DeleteAccountDialog instead of a password dialog of its own, and two
// texts changed ("إعادة المحاولة", "التسجيل من جديد بنفس الإيميل ممكن").
// The tests that changed say so; their new expectation is written before
// the run that follows.

import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/screens/auth_gate.dart';
import 'package:munji_app/services/account_service.dart';
import 'package:munji_app/theme/munji_theme.dart';
import 'package:munji_app/widgets/delete_account_dialog.dart';

import 'support/w1_fakes.dart';

void main() {
  late List<Object> resumes; // what each call answers: a state, or an error
  late int resumed, retried, serverDeletes;
  late FakeAuth auth;
  late AccountService account;
  Object? reloadError;
  Object? deleteError;
  late List<String> steps; // the dialog's monitoring hooks, when faked

  setUp(() async {
    await freshDevice();
    resumes = [];
    resumed = retried = serverDeletes = 0;
    reloadError = null;
    deleteError = null;
    steps = [];
    auth = FakeAuth(patientA);
    account = AccountService(
      auth: auth,
      db: FakeFirebaseFirestore(),
      push: FakePush(),
      accountDelete: () async {
        serverDeletes++;
        if (deleteError != null) throw deleteError!;
      },
    );
  });

  tearDown(freshDevice);

  // The screen's dialog, as the screen builds it (isPatient: true), but with
  // monitoring hooks that need no Firebase, as W1's tests do: the default
  // stopMonitoring builds MunjiDevice.registry on Firestore.
  Widget fakeHooks(AccountService a) => DeleteAccountDialog(
        isArabic: true,
        isPatient: true,
        service: a,
        stopMonitoring: () async => steps.add('stop'),
        forgetDevice: () async => steps.add('forget'),
        restartMonitoring: (_) => steps.add('restart'),
      );

  Future<void> screen(WidgetTester w,
      {bool ar = true, Widget Function(AccountService)? dialog}) async {
    final locale = Locale(ar ? 'ar' : 'en');
    await w.pumpWidget(MaterialApp(
      theme: munjiTheme(locale),
      locale: locale,
      supportedLocales: const [Locale('ar'), Locale('en')],
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      home: AccountProblemScreen(
        isArabic: ar,
        kind: AccountProblem.missingProfile,
        onRetry: () => retried++,
        reload: () async {
          if (reloadError != null) throw reloadError!;
        },
        resume: () async {
          final r = resumes[resumed++];
          if (r is ResumeState) return r;
          throw r;
        },
        account: account,
        deleteDialog: dialog,
      ),
    ));
    await w.pumpAndSettle();
  }

  const deleteButton = 'حذف هذا الحساب والبدء من جديد';

  // D13 deleted: the message "انحذف حسابك. التسجيل من جديد بنفس الإيميل
  // ممكن." (the text changed on 29 Dec) and a sign-out button, which signs
  // out once. No delete button, no "try again".
  // Result: passed on the first run (27 Dec 2026), with the old text.
  // Result after the change: passed on the first run (29 Dec 2026).
  testWidgets('D13 deleted: the message and sign out', (w) async {
    resumes = [ResumeState.deleted];
    await screen(w);
    expect(resumed, 1);
    expect(find.text('انحذف حسابك. التسجيل من جديد بنفس الإيميل ممكن.'), findsOneWidget);
    expect(find.text(deleteButton), findsNothing);
    expect(find.text('إعادة المحاولة'), findsNothing);
    await w.tap(find.text('تسجيل الخروج'));
    await w.pump();
    expect(auth.signOuts, 1);
  });

  // The same in English.
  // Result: passed on the first run (27 Dec 2026).
  // Result on b04fb00: passed (29 Dec 2026).
  testWidgets('D13 deleted, in English', (w) async {
    resumes = [ResumeState.deleted];
    await screen(w, ar: false);
    expect(find.text('Your account was deleted. You can sign up again with the same email.'),
        findsOneWidget);
    expect(find.text('Sign out'), findsOneWidget);
  });

  // D13 none, with W1's dialog (changed on 29 Dec): the delete button opens
  // DeleteAccountDialog with the patient's text. Cancelled, nothing is
  // deleted. With the password and "حذف نهائي", the server's delete is
  // called exactly once, then sign-out, once.
  // Result: passed on the first run (27 Dec 2026), with the old dialog.
  // Result after the change: failed on the first run (29 Dec), from the
  // test's setup, not the screen: the dialog's default stopMonitoring
  // builds MunjiDevice.registry on Firestore, which a test has not got. The
  // test now gives the dialog fake monitoring hooks, as W1's tests do, and
  // checks the screen's own dialog separately (the next test). The
  // expectation is unchanged. Passed on the second run (29 Dec 2026).
  testWidgets('D13 none: W1\'s dialog, the delete once', (w) async {
    resumes = [ResumeState.none];
    await screen(w, dialog: fakeHooks);
    expect(find.text('حسابك غير مكتمل'), findsOneWidget);
    await w.tap(find.text(deleteButton));
    await w.pumpAndSettle();
    expect(find.textContaining('سيُحذف نهائيًا'), findsOneWidget);
    await w.tap(find.text('إلغاء'));
    await w.pumpAndSettle();
    expect(find.byType(DeleteAccountDialog), findsNothing);
    expect(serverDeletes, 0);

    await w.tap(find.text(deleteButton));
    await w.pumpAndSettle();
    await w.enterText(find.byType(TextField), 'pw-for-test');
    await w.tap(find.text('حذف نهائي'));
    await w.pumpAndSettle();
    expect(serverDeletes, 1);
    expect(auth.signOuts, 1);
    expect(steps, ['stop', 'forget']);
    expect(find.byType(DeleteAccountDialog), findsNothing);
  });

  // New on 29 Dec, written before its first run: the screen's own dialog
  // (nothing injected) is the patient's (isPatient: true), and its
  // restartMonitoring does nothing: called here, it touches no device (the
  // default would build MunjiDevice.registry, and throw without Firebase).
  // Result: passed on the first run (29 Dec 2026).
  testWidgets('D13 none: the screen\'s own dialog', (w) async {
    resumes = [ResumeState.none];
    await screen(w);
    await w.tap(find.text(deleteButton));
    await w.pumpAndSettle();
    final dialog = w.widget<DeleteAccountDialog>(find.byType(DeleteAccountDialog));
    expect(dialog.isPatient, isTrue);
    expect(dialog.service, same(account));
    dialog.restartMonitoring(true); // a no-op: no throw
    await w.tap(find.text('إلغاء'));
    await w.pumpAndSettle();
    expect(serverDeletes, 0);
  });

  // New on 29 Dec: the server's delete fails → the dialog stays open with
  // the error, nothing is signed out, and the screen is still there.
  // Result: failed on the first run (29 Dec), for the same setup reason as
  // above; now with the fake hooks, the expectation unchanged. Passed on
  // the second run (29 Dec 2026).
  testWidgets('D13 none: a failed delete stays in the dialog', (w) async {
    resumes = [ResumeState.none];
    deleteError = StateError('server down');
    await screen(w, dialog: fakeHooks);
    await w.tap(find.text(deleteButton));
    await w.pumpAndSettle();
    await w.enterText(find.byType(TextField), 'pw-for-test');
    await w.tap(find.text('حذف نهائي'));
    await w.pumpAndSettle();
    expect(serverDeletes, 1);
    expect(auth.signOuts, 0);
    expect(find.byType(DeleteAccountDialog), findsOneWidget);
    await w.tap(find.text('إلغاء'));
    await w.pumpAndSettle();
    expect(find.text(deleteButton), findsOneWidget);
  });

  // Offline: the screen as it is, "إعادة المحاولة" (the text changed on 29
  // Dec, was "حاول مرة ثانية") and no delete button; pressed, the profile
  // and the server are asked again.
  // Result: passed on the first run (27 Dec 2026), with the old text.
  // Result after the change: passed on the first run (29 Dec 2026).
  testWidgets('offline: the current screen and try again', (w) async {
    resumes = [StateError('offline'), ResumeState.none];
    await screen(w);
    expect(find.text('حسابك غير مكتمل'), findsOneWidget);
    expect(find.text(deleteButton), findsNothing);
    expect(find.text('حاول مرة ثانية'), findsNothing);
    await w.tap(find.text('إعادة المحاولة'));
    await w.pumpAndSettle();
    expect(retried, 1);
    expect(resumed, 2);
    expect(find.text(deleteButton), findsOneWidget);
  });

  // The sign-in account is gone already (deleted in the console): signed
  // out at once, the server not asked.
  // Result: passed on the first run (27 Dec 2026).
  // Result on b04fb00: passed (29 Dec 2026).
  testWidgets('a deleted sign-in account signs out at once', (w) async {
    reloadError = FirebaseAuthException(code: 'user-not-found');
    await screen(w);
    expect(auth.signOuts, 1);
    expect(resumed, 0);
  });
}
