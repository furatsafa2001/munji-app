import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The phone's push token (FCM), behind a small interface so tests can
/// use a fake one.
abstract interface class PushTokenSource {
  Future<String?> getToken();
  Stream<String> get onTokenRefresh;
  Future<void> deleteToken();
}

class FirebasePushTokenSource implements PushTokenSource {
  FirebaseMessaging get _fm => FirebaseMessaging.instance;

  @override
  Future<String?> getToken() => _fm.getToken();

  @override
  Stream<String> get onTokenRefresh => _fm.onTokenRefresh;

  @override
  Future<void> deleteToken() => _fm.deleteToken();
}

/// Keeps this phone's push token in `users/{uid}.fcmTokens`, so the server
/// can push a patient's alerts to the caregivers' phones.
///
/// All the token work of the app is here:
/// - [start]: after sign-in and on every launch with a profile. Adds the
///   token with arrayUnion, never overwriting, so the user's other phones
///   stay. Also adds refreshed tokens.
/// - [signOut]: removes this phone's token, then deletes it, then signs
///   out, so whoever signs in next on this phone never gets the last
///   user's alerts.
/// - [deleteAccount]: after the server deleted the account (and with it
///   the document), deletes the token, then signs out.
/// - [signedOutElsewhere]: the user is gone without either of those (the
///   account disabled or deleted in the console, the session revoked).
///   Deletes the token. If the app was not running then, the next sign-in
///   of someone else on this phone deletes it first (see [ownerKey]).
///
/// No network never blocks sign-in or sign-out: every step has a time
/// limit, and a failed save is tried again when the app comes back to the
/// front, and on the next launch. A caregiver may leave the app open for
/// days; waiting for a relaunch would leave them without alerts. A failed
/// deleteToken is remembered on the phone: on the next try it goes first,
/// and no token is added until it succeeds.
///
/// The token never goes to the log: only "token saved" or an error code.
class PushTokens with WidgetsBindingObserver {
  PushTokens({
    PushTokenSource? source,
    FirebaseFirestore? db,
    SharedPreferencesAsync? prefs,
    void Function(String message)? log,
    this.timeout = const Duration(seconds: 10),
  })  : _sourceOverride = source,
        _dbOverride = db,
        _prefsOverride = prefs,
        _log = log ?? debugPrint;

  static PushTokens? _instance;

  /// Made on first use, so nothing touches Firebase until it is needed.
  static PushTokens get instance => _instance ??= PushTokens();

  /// The phone-wide flag: this phone's token may still be live and must be
  /// deleted before any token is added again.
  static const pendingDeleteKey = 'push_token_delete_pending';

  /// The user whose profile holds this phone's token. Cleared by [signOut],
  /// [deleteAccount] and [signedOutElsewhere]. Still set for someone else at
  /// [start]: that user left without the app knowing, so their profile may
  /// still hold a live token, and it is deleted before any is added.
  static const ownerKey = 'push_token_owner';

  final Duration timeout;
  final PushTokenSource? _sourceOverride;
  final FirebaseFirestore? _dbOverride;
  final SharedPreferencesAsync? _prefsOverride;
  final void Function(String) _log;

  late final PushTokenSource _source =
      _sourceOverride ?? FirebasePushTokenSource();
  late final FirebaseFirestore _db = _dbOverride ?? FirebaseFirestore.instance;
  late final SharedPreferencesAsync _prefs =
      _prefsOverride ?? SharedPreferencesAsync();

  String? _uid;
  // Bumped on every start and stop, so work from an older session that
  // finishes late writes nothing.
  int _session = 0;
  StreamSubscription<String>? _refresh;
  bool _observing = false;
  // The last try did not save the token (or a delete is still pending).
  bool _needsRetry = false;
  bool _trying = false;

  /// Once per signed-in user per run; a second call for the same user does
  /// nothing. Never throws.
  Future<void> start(String uid) async {
    if (_uid == uid) return;
    stop();
    _uid = uid;
    final session = _session;
    _refresh = _source.onTokenRefresh.listen(
      (t) => _add(uid, session, t),
      onError: (Object e) => _log('[push] refresh failed: ${_code(e)}'),
    );
    if (!_observing) {
      _observing = true;
      WidgetsBinding.instance.addObserver(this);
    }
    await _forgetOtherOwner(uid);
    await _try(uid, session);
  }

  /// The user is gone (auth is null), and not through [signOut] or
  /// [deleteAccount], which stop first. Their profile can no longer be
  /// written, so no arrayRemove: deleting the token makes the copy there
  /// dead. A failed delete is kept as pending, like in [signOut].
  Future<void> signedOutElsewhere() async {
    if (_uid == null) return;
    stop();
    _log('[push] signed out elsewhere');
    await _deleteToken();
    await _forgetOwner();
  }

  /// Back in the app: one more try, only if the last one did not save.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final uid = _uid;
    if (state != AppLifecycleState.resumed || uid == null || !_needsRetry) {
      return;
    }
    _try(uid, _session);
  }

  /// A pending delete first; then the token, only once nothing is pending.
  /// One try at a time.
  Future<void> _try(String uid, int session) async {
    _needsRetry = true;
    if (_trying) return;
    _trying = true;
    try {
      if (!await _clearPendingDelete()) return;
      if (session != _session) return;
      final String? token;
      try {
        token = await _source.getToken().timeout(timeout);
      } catch (e) {
        _log('[push] get failed: ${_code(e)}');
        return;
      }
      // A save that ends after another user signed in is not theirs.
      if (await _add(uid, session, token) && session == _session) {
        _needsRetry = false;
      }
    } finally {
      _trying = false;
    }
  }

  /// Stops listening for refreshed tokens and for the app coming back.
  /// Touches no token.
  void stop() {
    _session++;
    _uid = null;
    _needsRetry = false;
    _refresh?.cancel();
    _refresh = null;
    if (_observing) {
      _observing = false;
      WidgetsBinding.instance.removeObserver(this);
    }
  }

  /// Every sign-out of the app goes through here. [uid] is the user
  /// signing out (null when there is none). [authSignOut] runs last and
  /// is the only step whose error is passed on.
  Future<void> signOut({
    required String? uid,
    required Future<void> Function() authSignOut,
  }) async {
    stop();
    if (uid != null) {
      try {
        final token = await _source.getToken().timeout(timeout);
        if (token != null) {
          await _users.doc(uid).update({
            'fcmTokens': FieldValue.arrayRemove([token]),
          }).timeout(timeout);
          _log('[push] token removed');
        }
      } catch (e) {
        _log('[push] remove failed: ${_code(e)}');
      }
    }
    await _deleteToken();
    await _forgetOwner();
    await authSignOut();
  }

  /// Deleting the account. [callDelete] is the server call; if it throws,
  /// the error is passed on and no token is touched. On success the token
  /// is deleted (no arrayRemove: the document is gone), then [authSignOut].
  Future<void> deleteAccount({
    required Future<void> Function() callDelete,
    required Future<void> Function() authSignOut,
  }) async {
    await callDelete();
    stop();
    await _deleteToken();
    await _forgetOwner();
    await authSignOut();
  }

  CollectionReference<Map<String, dynamic>> get _users =>
      _db.collection('users');

  /// True when the token is on the profile.
  Future<bool> _add(String uid, int session, String? token) async {
    if (token == null || token.isEmpty) return false;
    if (session != _session) return false;
    try {
      if (await _prefs.getBool(pendingDeleteKey) == true) return false;
      await _users.doc(uid).update({
        'fcmTokens': FieldValue.arrayUnion([token]),
      }).timeout(timeout);
      _log('[push] token saved');
    } catch (e) {
      _log('[push] save failed: ${_code(e)}');
      return false;
    }
    // Only for the user still signed in: a late save of the last one is
    // followed by their sign-out's deleteToken.
    if (session == _session) {
      try {
        await _prefs.setString(ownerKey, uid);
      } catch (e) {
        _log('[push] owner not kept: ${_code(e)}');
      }
    }
    return true;
  }

  /// A token saved for another user who left without the app knowing:
  /// mark it to be deleted before anything is added for [uid].
  Future<void> _forgetOtherOwner(String uid) async {
    try {
      final owner = await _prefs.getString(ownerKey);
      if (owner == null || owner == uid) return;
      await _prefs.setBool(pendingDeleteKey, true);
      await _prefs.remove(ownerKey);
      _log('[push] token of another user to delete');
    } catch (e) {
      _log('[push] owner not read: ${_code(e)}');
    }
  }

  Future<void> _forgetOwner() async {
    try {
      await _prefs.remove(ownerKey);
    } catch (e) {
      _log('[push] owner not cleared: ${_code(e)}');
    }
  }

  /// Deletes the token; on failure remembers to do it on the next launch.
  Future<void> _deleteToken() async {
    try {
      await _source.deleteToken().timeout(timeout);
      await _prefs.remove(pendingDeleteKey);
      _log('[push] token deleted');
    } catch (e) {
      _log('[push] delete failed: ${_code(e)}');
      try {
        await _prefs.setBool(pendingDeleteKey, true);
      } catch (e) {
        _log('[push] pending not kept: ${_code(e)}');
      }
    }
  }

  /// True when no delete is pending any more.
  Future<bool> _clearPendingDelete() async {
    try {
      if (await _prefs.getBool(pendingDeleteKey) != true) return true;
    } catch (e) {
      _log('[push] pending not read: ${_code(e)}');
      return false;
    }
    await _deleteToken();
    try {
      return await _prefs.getBool(pendingDeleteKey) != true;
    } catch (_) {
      return false;
    }
  }

  /// Only a code: an error's message can carry a path or a token.
  static String _code(Object e) => switch (e) {
        FirebaseException(:final code) => code,
        TimeoutException() => 'timeout',
        _ => e.runtimeType.toString(),
      };
}
