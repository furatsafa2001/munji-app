import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';

import '../services/account_service.dart';
import '../services/alert_outbox.dart';
import '../services/alert_push.dart';
import '../services/background_monitor.dart';
import '../services/device_service.dart';
import '../services/med_doses.dart' show TimeZoneSync;
import '../services/med_reminders.dart';
import '../services/push_tokens.dart';
import '../services/sos_service.dart';
import '../services/report_uploader.dart';
import '../services/strip_uploader.dart';
import '../theme/munji_theme.dart';
import '../widgets/delete_account_dialog.dart';
import '../widgets/dnd_card.dart';
import 'caregiver_screens.dart';
import 'device_screen.dart';
import 'meds_opener.dart';
import 'patient_alert_screen.dart';
import 'patient_shell.dart';

/// Decides where a verified user lands.
///
/// A patient who has never paired a device is sent through device setup once —
/// it is not optional, because Munji cannot monitor anything without it.
/// A paired patient lands on the home tabs; a caregiver on the list of
/// people they look after. The pairing flag lives in
/// Firestore (`devicePaired`) rather than in the device service, because the
/// service is rebuilt on every launch and would otherwise forget.
class AuthGate extends StatefulWidget {
  const AuthGate({
    super.key,
    required this.isArabic,
    required this.onLocaleChanged,
  });

  final bool isArabic;
  final ValueChanged<bool> onLocaleChanged;

  @override
  State<AuthGate> createState() => _AuthGateState();
}

class _AuthGateState extends State<AuthGate> {
  final _uid = FirebaseAuth.instance.currentUser!.uid;

  // Held in state so a locale change does not reopen it, and replaced on
  // retry, because a stream that failed (rules, network) stays failed.
  late Stream<DocumentSnapshot<Map<String, dynamic>>> _profile = _open();

  // On a fresh install the local cache answers first, with "no document".
  // Give the server this long before calling it a connection problem.
  static const _serverGrace = Duration(seconds: 8);
  Timer? _grace;
  bool _graceOver = false;

  @override
  void initState() {
    super.initState();
    _startGrace();
  }

  @override
  void dispose() {
    _grace?.cancel();
    super.dispose();
  }

  void _startGrace() {
    _grace?.cancel();
    _graceOver = false;
    _grace = Timer(_serverGrace, () {
      if (mounted) setState(() => _graceOver = true);
    });
  }

  // includeMetadataChanges, so the server's answer arrives even when it
  // matches the cache (both "no document"), and we can tell the two apart.
  Stream<DocumentSnapshot<Map<String, dynamic>>> _open() => FirebaseFirestore
      .instance
      .collection('users')
      .doc(_uid)
      .snapshots(includeMetadataChanges: true);

  // The language saved in the profile is applied once per sign-in, so a
  // choice made in Profile survives restarts.
  bool _localeApplied = false;

  void _retry() => setState(() {
        _profile = _open();
        _startGrace();
      });

  @override
  Widget build(BuildContext context) {
    final isArabic = widget.isArabic;
    final onLocaleChanged = widget.onLocaleChanged;
    final uid = _uid;

    return StreamBuilder<DocumentSnapshot<Map<String, dynamic>>>(
      stream: _profile,
      builder: (context, snap) {
        // Every path out of here leads somewhere the user can act. A spinner
        // or "loading" that never ends is how a patient got stuck before.
        if (snap.hasError) {
          debugPrint('[authgate] error: ${snap.error}');
          return AccountProblemScreen(
            isArabic: isArabic,
            kind: AccountProblem.unreachable,
            onRetry: _retry,
          );
        }

        if (!snap.hasData) {
          return const Scaffold(
            body: Center(child: CircularProgressIndicator()),
          );
        }

        final doc = snap.data!;
        final data = doc.data();

        if (data == null) {
          // Only the server can say a profile is missing. A cache miss is
          // either the server still on its way or no connection.
          if (doc.metadata.isFromCache && !_graceOver) {
            return const Scaffold(
              body: Center(child: CircularProgressIndicator()),
            );
          }
          return AccountProblemScreen(
            isArabic: isArabic,
            kind: doc.metadata.isFromCache
                ? AccountProblem.unreachable
                : AccountProblem.missingProfile,
            onRetry: _retry,
          );
        }

        // A document without a valid role was not made by sign-up (it was
        // edited by hand, or half-deleted). Never guess a role for it.
        final role = data['role'];
        if (role != 'patient' && role != 'caregiver') {
          return AccountProblemScreen(
            isArabic: isArabic,
            kind: AccountProblem.missingProfile,
            onRetry: _retry,
          );
        }

        final isPatient = role == 'patient';
        final paired = data['devicePaired'] == true;

        if (!_localeApplied) {
          _localeApplied = true;
          final wantArabic = data['locale'] != 'en';
          if (wantArabic != isArabic) {
            WidgetsBinding.instance
                .addPostFrameCallback((_) => onLocaleChanged(wantArabic));
          }
        }

        // This phone's push token on the profile, for patient and caregiver
        // alike. Once per user per run; a failure is tried on next launch.
        PushTokens.instance.start(uid);

        // A caregiver's phone opens a patient's alert from its push, and
        // shows the push itself while the app is open. Once per run.
        if (isPatient) {
          AlertPush.instance.stop();
        } else {
          unawaited(AlertPush.instance.start(isArabic: isArabic));
        }

        // The AI's alerts are kept and sent for this patient. Before the AI
        // starts, so that its first alert already has its patient.
        if (isPatient) {
          AlertOutbox.instance.start(uid);
          StripUploader.instance.start(uid);
          ReportUploader.instance.start(uid);
        } else {
          AlertOutbox.instance.stop();
          StripUploader.instance.stop();
          ReportUploader.instance.stop();
        }

        // Screen-off monitoring, once there is a patch to monitor.
        if (isPatient && paired) {
          BackgroundMonitor.start(isArabic: isArabic);
          MunjiDevice.startAi();
        } else {
          BackgroundMonitor.stop();
          MunjiDevice.stopAi();
        }

        // Only a patient's phone reports device status. start() is a no-op
        // once running, so rebuilds of this stream do not restart it.
        if (isPatient) {
          MunjiDevice.registry.start();
          MunjiDevice.hourly.start();
        }

        // Medicine reminders ring on the patient's phone only, with or
        // without a patch. Also a no-op once running.
        if (isPatient) {
          MedReminders.instance.start(uid, isArabic: isArabic);
          // The medicines' clock for the server: the phone's zone, written
          // only when it changed.
          unawaited(TimeZoneSync.instance.start(uid));
        } else {
          MedReminders.instance.stop();
        }

        // An SOS that did not reach the server goes on being sent.
        if (isPatient) {
          SosAlerts.instance.start(uid);
        } else {
          SosAlerts.instance.stop();
        }

        if (isPatient && !paired) {
          return DeviceScreen(
            isArabic: isArabic,
            mode: DeviceScreenMode.setup,
            onDone: () async {
              await FirebaseFirestore.instance
                  .collection('users')
                  .doc(uid)
                  .update({'devicePaired': true});
              // The stream above picks the change up and swaps the screen.
            },
          );
        }

        if (isPatient) {
          return DndFirstTime(
            uid: uid,
            isArabic: isArabic,
            child: PatientAlertHost(
              patientId: uid,
              isArabic: isArabic,
              child: MedsOpener(
                patientId: uid,
                isArabic: isArabic,
                child: PatientShell(
                  isArabic: isArabic,
                  onLocaleChanged: onLocaleChanged,
                  fullName: (data['fullName'] ?? '') as String,
                ),
              ),
            ),
          );
        }

        return DndFirstTime(
          uid: uid,
          isArabic: isArabic,
          child: CaregiverMedsOpener(
            uid: uid,
            isArabic: isArabic,
            child: CaregiverShell(
              isArabic: isArabic,
              onLocaleChanged: onLocaleChanged,
            ),
          ),
        );
      },
    );
  }
}

enum AccountProblem { unreachable, missingProfile }

/// What `accountResume` says of an account without a profile.
enum ResumeState { deleted, none }

/// Asks the server whether a deletion of this account stopped half way, and
/// finishes it if so (functions/src/accounts.js).
Future<ResumeState> callAccountResume() async {
  final r = await FirebaseFunctions.instanceFor(region: 'me-central1')
      .httpsCallable('accountResume')
      .call<Map<String, dynamic>>();
  return r.data['state'] == 'deleted' ? ResumeState.deleted : ResumeState.none;
}

/// Shown when the signed-in user's profile cannot be loaded. Always offers a
/// way forward: try again, or sign out.
///
/// With no profile: a deletion that stopped half way is finished
/// (`accountResume`), and the person is told they can sign up again. If
/// there was none, they may delete this account themselves and start over.
class AccountProblemScreen extends StatefulWidget {
  const AccountProblemScreen({
    super.key,
    required this.isArabic,
    required this.kind,
    required this.onRetry,
    this.reload,
    this.resume,
    this.account,
    this.deleteDialog,
    this.signOut,
  });

  final bool isArabic;
  final AccountProblem kind;
  final VoidCallback onRetry;

  /// For tests; the app asks Firebase Auth, the server and AccountService.
  final Future<void> Function()? reload;
  final Future<ResumeState> Function()? resume;
  final AccountService? account;

  /// For tests, as in DeviceScreen: the app shows [DeleteAccountDialog].
  final Widget Function(AccountService account)? deleteDialog;
  final Future<void> Function()? signOut;

  @override
  State<AccountProblemScreen> createState() => _AccountProblemScreenState();
}

enum _Check { asking, deleted, none, failed }

class _AccountProblemScreenState extends State<AccountProblemScreen> {
  bool _signingOut = false;
  _Check _check = _Check.asking;
  late final AccountService _account = widget.account ?? AccountService();

  bool get ar => widget.isArabic;

  @override
  void initState() {
    super.initState();
    if (widget.kind == AccountProblem.missingProfile) _ask();
  }

  /// The phone keeps a session even after the account is deleted in the
  /// console (or the app reinstalled: iOS keeps it in the Keychain). Asking
  /// the server tells us at once, and a deleted account goes straight back
  /// to sign-in. Then the server is asked whether a deletion stopped half
  /// way.
  Future<void> _ask() async {
    if (mounted) setState(() => _check = _Check.asking);
    try {
      await (widget.reload ??
          () async => FirebaseAuth.instance.currentUser?.reload())();
    } on FirebaseAuthException catch (e) {
      const gone = {
        'user-not-found',
        'user-disabled',
        'user-token-expired',
        'invalid-user-token',
      };
      if (gone.contains(e.code)) {
        await _signOut();
        return;
      }
    } catch (_) {
      // offline: the server is asked anyway, and will fail too
    }
    try {
      final state = await (widget.resume ?? callAccountResume)();
      if (!mounted) return;
      setState(() => _check =
          state == ResumeState.deleted ? _Check.deleted : _Check.none);
    } catch (e) {
      debugPrint('[account] resume: ${e.runtimeType}');
      if (mounted) setState(() => _check = _Check.failed);
    }
  }

  Future<void> _signOut() async {
    if (_signingOut) return;
    if (mounted) setState(() => _signingOut = true);
    // main.dart listens to auth and shows sign-in once this completes.
    await (widget.signOut ?? _account.signOut)();
  }

  Future<void> _retry() async {
    widget.onRetry();
    if (widget.kind == AccountProblem.missingProfile) await _ask();
  }

  /// The profile's dialog (W1). It deletes, then AccountService signs out,
  /// and main.dart shows sign-in. With no profile the role is not known:
  /// the patient's text, which names everything the server deletes for any
  /// account. Nothing was monitoring on this screen (AuthGate starts it only
  /// for a profile), so a failed delete has nothing to put back.
  Future<void> _delete() async {
    await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) =>
          widget.deleteDialog?.call(_account) ??
          DeleteAccountDialog(
            isArabic: ar,
            isPatient: true,
            service: _account,
            restartMonitoring: (_) {},
          ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final missing = widget.kind == AccountProblem.missingProfile;
    final deleted = missing && _check == _Check.deleted;
    final busy = _signingOut;

    final title = deleted
        ? (ar ? 'انحذف حسابك' : 'Your account was deleted')
        : missing
            ? (ar ? 'حسابك غير مكتمل' : 'Your account is incomplete')
            : (ar ? 'تعذّر تحميل حسابك' : 'We could not load your account');
    final body = deleted
        ? (ar
            ? 'انحذف حسابك. التسجيل من جديد بنفس الإيميل ممكن.'
            : 'Your account was deleted. You can sign up again with the same email.')
        : missing
            ? (ar
                ? 'لم نجد بيانات حسابك. سجّل الخروج ثم أنشئ حسابًا جديدًا، أو تواصل مع الدعم.'
                : 'We could not find your account details. Sign out and create a new account, or contact support.')
            : (ar
                ? 'تأكد من اتصالك بالإنترنت ثم حاول مرة أخرى.'
                : 'Check your internet connection, then try again.');
    final retry = ar ? 'إعادة المحاولة' : 'Try again';

    return Scaffold(
      backgroundColor: MunjiColors.bg,
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(MunjiSpace.xxl),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  deleted
                      ? Icons.check_circle_outline_rounded
                      : missing
                          ? Icons.person_off_outlined
                          : Icons.cloud_off_outlined,
                  size: 56,
                  color: MunjiColors.muted,
                ),
                const SizedBox(height: MunjiSpace.xl),
                Text(title, style: MunjiText.h2, textAlign: TextAlign.center),
                const SizedBox(height: MunjiSpace.md),
                Text(body, style: MunjiText.body, textAlign: TextAlign.center),
                const SizedBox(height: MunjiSpace.xxl + MunjiSpace.sm),
                if (deleted)
                  SizedBox(
                    width: double.infinity,
                    height: 52,
                    child: ElevatedButton(
                      onPressed: busy ? null : _signOut,
                      child: Text(ar ? 'تسجيل الخروج' : 'Sign out'),
                    ),
                  )
                else ...[
                  SizedBox(
                    width: double.infinity,
                    height: 52,
                    child: ElevatedButton(
                      onPressed: busy ? null : _retry,
                      child: Text(retry),
                    ),
                  ),
                  if (missing && _check == _Check.none) ...[
                    const SizedBox(height: MunjiSpace.sm),
                    SizedBox(
                      width: double.infinity,
                      height: 52,
                      child: OutlinedButton(
                        onPressed: busy ? null : _delete,
                        style: OutlinedButton.styleFrom(
                            foregroundColor: MunjiColors.red),
                        child: Text(ar
                            ? 'حذف هذا الحساب والبدء من جديد'
                            : 'Delete this account and start over'),
                      ),
                    ),
                  ],
                  const SizedBox(height: MunjiSpace.sm),
                  TextButton(
                    onPressed: busy ? null : _signOut,
                    child: Text(
                      ar ? 'تسجيل الخروج' : 'Sign out',
                      style: MunjiText.label.copyWith(color: MunjiColors.red),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
