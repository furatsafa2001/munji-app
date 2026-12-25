import 'dart:async';
import 'dart:io';

import 'package:cloud_functions/cloud_functions.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/services/account_service.dart';
import 'package:munji_app/services/push_tokens.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/in_memory_shared_preferences_async.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_async_platform_interface.dart';

// Made-up values, distinctive so a leak into the logs is easy to find.
const _tokA = 'tokA-this-phone-7f3c9e';
const _tokB = 'tokB-after-delete-2d81aa';
const _tokOther = 'tokO-other-phone-55b0e1';
const _uid1 = 'user-one-uid';
const _uid2 = 'user-two-uid';
const _email = 'someone@example.test';

FirebaseException _offline(String plugin) =>
    FirebaseException(plugin: plugin, code: 'unavailable');

/// This phone's FirebaseMessaging. A delete makes the next token a new one.
class _FakeSource implements PushTokenSource {
  _FakeSource(this.events);
  final List<String> events;
  String token = _tokA;
  bool failGet = false;
  bool hangGet = false;
  bool failDelete = false;
  // When set, getToken waits for it.
  Completer<String?>? gate;
  final refresh = StreamController<String>.broadcast();

  @override
  Future<String?> getToken() async {
    events.add('getToken');
    if (hangGet) return Completer<String?>().future;
    final g = gate;
    if (g != null) return g.future;
    if (failGet) throw _offline('firebase_messaging');
    return token;
  }

  @override
  Stream<String> get onTokenRefresh => refresh.stream;

  @override
  Future<void> deleteToken() async {
    events.add('deleteToken');
    if (failDelete) throw _offline('firebase_messaging');
    token = _tokB;
  }
}

/// The phone's preferences; while [gate] is set, reading a flag waits.
base class _GatedPrefs extends InMemorySharedPreferencesAsync {
  _GatedPrefs() : super.empty();
  Completer<void>? gate;

  @override
  Future<bool?> getBool(String key, SharedPreferencesOptions options) async {
    final g = gate;
    if (g != null) await g.future;
    return super.getBool(key, options);
  }
}

class _FakeCred extends Fake implements UserCredential {}

class _FakeUser extends Fake implements User {
  _FakeUser(this.uid);
  @override
  final String uid;
  @override
  String? get email => _email;
  @override
  Future<UserCredential> reauthenticateWithCredential(
          AuthCredential credential) async =>
      _FakeCred();
  @override
  Future<String?> getIdToken([bool forceRefresh = false]) async => 'id-token';
}

/// Records sign-out, and what the profile held at that moment.
class _FakeAuth extends Fake implements FirebaseAuth {
  _FakeAuth(this.events, this.onSignOut, {String uid = _uid1})
      : currentUser = _FakeUser(uid);
  final List<String> events;
  final Future<void> Function() onSignOut;
  @override
  User? currentUser;
  @override
  Future<void> signOut() async {
    await onSignOut();
    events.add('signOut');
    currentUser = null;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FakeFirebaseFirestore db;
  late List<String> events;
  late List<String> logs;
  late _FakeSource source;
  late List<PushTokens> runs;

  setUp(() async {
    runs = [];
    SharedPreferencesAsyncPlatform.instance =
        InMemorySharedPreferencesAsync.empty();
    db = FakeFirebaseFirestore();
    events = [];
    logs = [];
    source = _FakeSource(events);
    await db.collection('users').doc(_uid1).set({
      'fcmTokens': [_tokOther]
    });
    await db.collection('users').doc(_uid2).set({'fcmTokens': <String>[]});
  });

  // No run of one test is left listening to the app's lifecycle in the next.
  tearDown(() {
    for (final r in runs) {
      r.stop();
    }
  });

  // One PushTokens is one run of the app on this phone.
  PushTokens launch({Duration timeout = const Duration(seconds: 10)}) {
    final run =
        PushTokens(source: source, db: db, log: logs.add, timeout: timeout);
    runs.add(run);
    return run;
  }

  // The app goes to the background and comes back to the front.
  Future<void> leaveAndComeBack() async {
    for (final s in [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(s);
    }
    await pumpEventQueue();
  }

  Future<List<String>> tokens(String uid) async =>
      List<String>.from((await db.collection('users').doc(uid).get())
          .data()!['fcmTokens'] as List);

  Future<bool?> pending() =>
      SharedPreferencesAsync().getBool(PushTokens.pendingDeleteKey);

  // Expected: the list holds the other phone's token and this phone's.
  test('F1 sign-in keeps the other phone and adds this one', () async {
    await launch().start(_uid1);
    expect(await tokens(_uid1), [_tokOther, _tokA]);
  });

  // Expected: this phone's token appears once, after a second start in the
  // same run and after the next launch.
  test('F2 the same token twice is kept once', () async {
    final run = launch();
    await run.start(_uid1);
    await run.start(_uid1);
    await launch().start(_uid1);
    expect(await tokens(_uid1), [_tokOther, _tokA]);
  });

  // Expected: a refreshed token is added next to the others.
  test('F3 onTokenRefresh adds the new token', () async {
    await launch().start(_uid1);
    source.refresh.add('tokR-refreshed-91c4');
    await pumpEventQueue();
    expect(await tokens(_uid1), [_tokOther, _tokA, 'tokR-refreshed-91c4']);
  });

  // Expected: at the moment of signOut the list holds only the other
  // phone's token, deleteToken was called, and signOut is the last step.
  test('F4 sign-out removes this phone, deletes the token, then signs out',
      () async {
    final run = launch();
    await run.start(_uid1);
    List<String>? atSignOut;
    await run.signOut(
      uid: _uid1,
      authSignOut: () async {
        atSignOut = await tokens(_uid1);
        events.add('signOut');
      },
    );
    expect(atSignOut, [_tokOther]);
    expect(events.where((e) => e == 'deleteToken'), hasLength(1));
    expect(events.last, 'signOut');
    expect(events.indexOf('deleteToken'), lessThan(events.indexOf('signOut')));
    expect(await pending(), isNull);
    // a refresh after sign-out adds nothing
    source.refresh.add('tokR-late-0a1b');
    await pumpEventQueue();
    expect(await tokens(_uid1), [_tokOther]);
  });

  // Expected: start() completes without throwing in all three cases, and
  // the profile is unchanged.
  test('F5 a failed save never stops sign-in', () async {
    source.failGet = true;
    await launch().start(_uid1);
    expect(await tokens(_uid1), [_tokOther]);

    source.failGet = false;
    await launch().start('no-such-user'); // update on a missing document

    source.hangGet = true;
    await launch(timeout: const Duration(milliseconds: 50)).start(_uid1);
    expect(await tokens(_uid1), [_tokOther]);
    expect(logs, contains('[push] get failed: timeout'));
  });

  // Expected: every path writes a log line, and none holds a token, a uid
  // or an email.
  test('F6 no token in the logs', () async {
    final run = launch();
    await run.start(_uid1); // saved
    source.refresh.add('tokR-refreshed-91c4');
    await pumpEventQueue();
    await run.signOut(uid: _uid1, authSignOut: () async {}); // removed, deleted
    source.failGet = true;
    await launch().start(_uid1); // get failed
    source.failGet = false;
    await launch().start('no-such-user'); // save failed
    source.failDelete = true;
    await launch().signOut(uid: _uid1, authSignOut: () async {}); // delete failed
    await launch().start(_uid2); // pending delete failed again

    expect(logs, isNotEmpty);
    expect(logs, contains('[push] token saved'));
    for (final line in logs) {
      for (final secret in [
        _tokA,
        _tokB,
        _tokOther,
        'tokR-refreshed-91c4',
        _uid1,
        _uid2,
        _email,
      ]) {
        expect(line.contains(secret), isFalse, reason: line);
      }
    }
  });

  group('F7 deleting the account', () {
    // Expected: callDelete, then deleteToken, then signOut; no getToken
    // and no arrayRemove after callDelete (the list still holds this
    // phone's token, since the fake server leaves the document).
    test('success: deleteToken after accountDelete, before signOut',
        () async {
      final push = launch();
      await push.start(_uid1);
      final auth = _FakeAuth(events, () async {});
      final account = AccountService(
        auth: auth,
        db: db,
        push: push,
        accountDelete: () async => events.add('accountDelete'),
      );
      events.clear();
      await account.deleteAccount('password-1');
      expect(events, ['accountDelete', 'deleteToken', 'signOut']);
      expect(await tokens(_uid1), [_tokOther, _tokA]);
    });

    // Expected: an AccountException 'delete-failed:unavailable', and no
    // token call and no signOut at all.
    test('failure: no token call', () async {
      final push = launch();
      await push.start(_uid1);
      final auth = _FakeAuth(events, () async {});
      final account = AccountService(
        auth: auth,
        db: db,
        push: push,
        accountDelete: () async {
          events.add('accountDelete');
          throw FirebaseFunctionsException(
              message: 'offline', code: 'unavailable');
        },
      );
      events.clear();
      await expectLater(
        account.deleteAccount('password-1'),
        throwsA(isA<AccountException>()
            .having((e) => e.code, 'code', 'delete-failed:unavailable')),
      );
      expect(events, ['accountDelete']);
      expect(await tokens(_uid1), [_tokOther, _tokA]);
      expect(await pending(), isNull);
    });
  });

  group('F8 the sign-out in main.dart goes through the service', () {
    // Expected: same as F4, through AccountService().signOut(), which is
    // what the main.dart button now calls.
    test('AccountService.signOut does what F4 does', () async {
      final push = launch();
      await push.start(_uid1);
      List<String>? atSignOut;
      final auth = _FakeAuth(events, () async {
        atSignOut = await tokens(_uid1);
      });
      await AccountService(auth: auth, db: db, push: push).signOut();
      expect(atSignOut, [_tokOther]);
      expect(events.indexOf('deleteToken'), lessThan(events.indexOf('signOut')));
      expect(events.last, 'signOut');
      expect(auth.currentUser, isNull);
    });

    // Expected: no file in lib/ calls signOut() on FirebaseAuth directly;
    // the only route is AccountService -> PushTokens.signOut.
    test('no direct FirebaseAuth signOut call in lib/', () {
      final direct = RegExp(r'(FirebaseAuth\.instance|_auth|auth)\.signOut\(\)');
      final hits = <String>[];
      for (final f in Directory('lib').listSync(recursive: true)) {
        if (f is! File || !f.path.endsWith('.dart')) continue;
        final lines = f.readAsLinesSync();
        for (var i = 0; i < lines.length; i++) {
          if (direct.hasMatch(lines[i])) hits.add('${f.path}:${i + 1}');
        }
      }
      expect(hits, isEmpty);
      final main = File('lib/main.dart').readAsStringSync();
      expect(main, contains('AccountService().signOut()'));
    });
  });

  // Expected: sign-out offline still signs out and keeps the pending flag.
  // The next launch, user two: deleteToken is tried first and fails, so no
  // token is added (not even a refreshed one). The launch after that:
  // deleteToken succeeds, the flag is gone, and the new token (not the old
  // one) is added to user two.
  test('F9 offline sign-out, then another user: no token until deleteToken '
      'succeeds', () async {
    final first = launch();
    await first.start(_uid1);
    source.failGet = true;
    source.failDelete = true;
    var signedOut = false;
    await first.signOut(uid: _uid1, authSignOut: () async => signedOut = true);
    expect(signedOut, isTrue);
    expect(await pending(), isTrue);

    source.failGet = false;
    events.clear();
    final second = launch();
    await second.start(_uid2);
    source.refresh.add('tokR-while-pending-33aa');
    await pumpEventQueue();
    expect(events, ['deleteToken']);
    expect(await tokens(_uid2), isEmpty);
    expect(await pending(), isTrue);

    source.failDelete = false;
    events.clear();
    await launch().start(_uid2);
    expect(events, ['deleteToken', 'getToken']);
    expect(await pending(), isNull);
    expect(await tokens(_uid2), [_tokB]);
  });

  group('F10 a failed try is tried again when the app comes back', () {
    // Expected: no network at sign-in, nothing saved. Back in the app with
    // the network: one getToken, and this phone's token is saved next to
    // the other phone's. Back again: nothing to do, no getToken.
    test('the save failed: saved on resumed', () async {
      source.failGet = true;
      await launch().start(_uid1);
      expect(await tokens(_uid1), [_tokOther]);

      source.failGet = false;
      events.clear();
      await leaveAndComeBack();
      expect(events, ['getToken']);
      expect(await tokens(_uid1), [_tokOther, _tokA]);

      events.clear();
      await leaveAndComeBack();
      expect(events, isEmpty);
    });

    // Expected: with a delete pending and still failing at launch, only
    // deleteToken is tried and nothing is added. Back in the app with the
    // network: deleteToken first, then getToken, the flag is gone, and the
    // new token is saved.
    test('a delete pending: deleteToken first, then the token', () async {
      await SharedPreferencesAsync().setBool(PushTokens.pendingDeleteKey, true);
      source.failDelete = true;
      await launch().start(_uid2);
      expect(events, ['deleteToken']);
      expect(await tokens(_uid2), isEmpty);

      source.failDelete = false;
      events.clear();
      await leaveAndComeBack();
      expect(events, ['deleteToken', 'getToken']);
      expect(await pending(), isNull);
      expect(await tokens(_uid2), [_tokB]);
    });
  });

  // Expected: user one's getToken hangs; sign-out (stop) and user two signs
  // in while it still hangs, so user two's try returns at once. The old try
  // then ends and saves nothing (its session is over). Back in the app:
  // user two's token is saved; user one's list is unchanged.
  // Without the fix (_needsRetry set after the _trying check): the return
  // to the app does nothing and user two's list stays empty.
  test('F11 a try still running from the last user does not stop the retry',
      () async {
    final run = launch();
    source.gate = Completer<String?>();
    final first = run.start(_uid1);
    await pumpEventQueue();
    expect(events, ['getToken']);

    run.stop();
    await run.start(_uid2);

    final gate = source.gate!;
    source.gate = null;
    gate.complete(_tokA);
    await first;
    expect(await tokens(_uid1), [_tokOther]);
    expect(await tokens(_uid2), isEmpty);

    await leaveAndComeBack();
    expect(await tokens(_uid2), [_tokA]);
    expect(await tokens(_uid1), [_tokOther]);
  });

  // Expected: user one's save is held after its session check (here at
  // the read of the pending flag; on a phone, the update in flight).
  // Sign-out (stop) and user two signs in while it is held, so user two's
  // try returns at once. The old save then ends: it lands in user one's
  // list (it was started before the sign-out) and _add returns true, but
  // the session has changed, so user two still needs a retry. Back in the
  // app: user two's token is saved.
  // Without the session check: the return to the app does nothing and
  // user two's list stays empty.
  test('F12 a save that ends after the next user signed in does not stop '
      'the retry', () async {
    final prefs = _GatedPrefs();
    SharedPreferencesAsyncPlatform.instance = prefs;
    final run = launch();
    source.gate = Completer<String?>();
    final first = run.start(_uid1);
    await pumpEventQueue();
    expect(events, ['getToken']);

    final held = Completer<void>();
    prefs.gate = held;
    final token = source.gate!;
    source.gate = null;
    token.complete(_tokA);
    await pumpEventQueue();

    run.stop();
    await run.start(_uid2);

    prefs.gate = null;
    held.complete();
    await first;
    expect(await tokens(_uid1), [_tokOther, _tokA]);
    expect(await tokens(_uid2), isEmpty);

    await leaveAndComeBack();
    expect(await tokens(_uid2), [_tokA]);
  });

  group('F13 signed out without the app (auth turned null)', () {
    Future<String?> owner() =>
        SharedPreferencesAsync().getString(PushTokens.ownerKey);

    // Expected: while the app runs, auth turns null without our sign-out:
    // deleteToken is called, and no getToken or arrayRemove (the profile
    // can no longer be written, so user one's list still holds the now
    // dead token). No flag is left. User two then signs in and gets the
    // new token, never the old one.
    test('while the app runs: the token is deleted', () async {
      final run = launch();
      await run.start(_uid1);
      expect(await owner(), _uid1);
      events.clear();

      await run.signedOutElsewhere();
      expect(events, ['deleteToken']);
      expect(await tokens(_uid1), [_tokOther, _tokA]);
      expect(await pending(), isNull);
      expect(await owner(), isNull);

      events.clear();
      await run.start(_uid2);
      expect(events, ['getToken']);
      expect(await tokens(_uid2), [_tokB]);
    });

    // Expected: after the app's own sign-out, auth turning null does
    // nothing more: one deleteToken in all, from the sign-out.
    test('after our own sign-out: nothing more', () async {
      final run = launch();
      await run.start(_uid1);
      await run.signOut(uid: _uid1, authSignOut: () async {});
      await run.signedOutElsewhere();
      expect(events.where((e) => e == 'deleteToken'), hasLength(1));
    });

    // Expected: deleteToken fails offline, so the flag is kept; user two
    // gets nothing until a later deleteToken succeeds (as in F9).
    test('offline: the delete stays pending', () async {
      final run = launch();
      await run.start(_uid1);
      source.failDelete = true;
      await run.signedOutElsewhere();
      expect(await pending(), isTrue);

      await launch().start(_uid2);
      expect(await tokens(_uid2), isEmpty);
    });

    // Expected: it happened while the app was not running, so nothing ran
    // then. On the next launch, user two signs in: user one is still the
    // owner, so deleteToken goes first, then getToken, and user two gets
    // the new token. User two signing in again on a later launch is the
    // owner: no deleteToken.
    // (Comment fixed after the first run: it said "user one", while the
    // test checks user two. The test itself was not changed.)
    test('while the app was closed: deleted at the next sign-in of someone '
        'else', () async {
      await launch().start(_uid1);
      expect(await owner(), _uid1);

      events.clear();
      await launch().start(_uid2);
      expect(events, ['deleteToken', 'getToken']);
      expect(await tokens(_uid2), [_tokB]);
      expect(await owner(), _uid2);
      expect(await pending(), isNull);

      events.clear();
      await launch().start(_uid2);
      expect(events, ['getToken']);
    });
  });
}
