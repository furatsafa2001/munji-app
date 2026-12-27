import 'dart:async';
import 'dart:typed_data';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/l10n/alert_strings.dart' show AlertTier;
import 'package:munji_app/services/alert_service.dart';
import 'package:munji_app/services/device_service.dart';
import 'package:munji_app/services/ecg_capture.dart';
import 'package:munji_app/services/history_data.dart';
import 'package:munji_app/services/link_service.dart';
import 'package:munji_app/services/push_tokens.dart';
import 'package:munji_app/theme/munji_theme.dart';

// Made-up ids and names, for the W1 tests (screens wiring).
const patientA = 'patient-a-uid';
const patientB = 'patient-b-uid';
const caregiverC = 'caregiver-c-uid';
const testEmail = 'someone@example.test';

class _FakeCred extends Fake implements UserCredential {}

class FakeUser extends Fake implements User {
  FakeUser(this.uid);
  @override
  final String uid;
  @override
  String? get email => testEmail;
  @override
  Future<UserCredential> reauthenticateWithCredential(
          AuthCredential credential) async =>
      _FakeCred();
  @override
  Future<String?> getIdToken([bool forceRefresh = false]) async => 'id-token';
}

/// Counts sign-outs; the user turns null, as FirebaseAuth does.
class FakeAuth extends Fake implements FirebaseAuth {
  FakeAuth(String uid) : currentUser = FakeUser(uid);
  @override
  User? currentUser;
  int signOuts = 0;
  final _changes = StreamController<User?>.broadcast();

  @override
  Stream<User?> userChanges() => _changes.stream;

  @override
  Future<void> signOut() async {
    signOuts++;
    currentUser = null;
    _changes.add(null);
  }
}

/// The push token steps, without a phone: straight to what they wrap.
class FakePush extends Fake implements PushTokens {
  @override
  Future<void> signOut({
    required String? uid,
    required Future<void> Function() authSignOut,
  }) =>
      authSignOut();

  @override
  Future<void> deleteAccount({
    required Future<void> Function() callDelete,
    required Future<void> Function() authSignOut,
  }) async {
    await callDelete();
    await authSignOut();
  }
}

/// As main.dart's root: sign-in when the user is null, else [signedIn].
/// (The real SignInScreen builds AccountService() on Firebase.)
class AuthRoot extends StatelessWidget {
  const AuthRoot({super.key, required this.auth, required this.signedIn});
  final FakeAuth auth;
  final Widget signedIn;

  @override
  Widget build(BuildContext context) => StreamBuilder<User?>(
        stream: auth.userChanges(),
        initialData: auth.currentUser,
        builder: (context, snap) => snap.data == null
            ? const Scaffold(body: Center(child: Text('SIGN-IN')))
            : signedIn,
      );
}

/// Alerts by patient, as Firestore answers them: the newest 20 first.
class FakeEvents implements AlertEvents {
  FakeEvents(this.byPatient);
  final Map<String, List<AlertEvent>> byPatient;
  final asked = <String>[];

  @override
  Stream<List<AlertEvent>> latest(String patientId) {
    asked.add(patientId);
    final list = [...?byPatient[patientId]]
      ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return Stream.value(list.take(20).toList());
  }

  @override
  Stream<AlertEvent?> one(String patientId, String eventId) => Stream.value(
      byPatient[patientId]?.where((e) => e.eventId == eventId).firstOrNull);
}

AlertEvent event(
  String patientId,
  String id,
  String kind,
  AlertTier tier,
  DateTime at, {
  String status = 'sent',
  String? stripId,
  AlertAck? ack,
}) =>
    AlertEvent(
      eventId: id,
      patientId: patientId,
      kind: kind,
      tier: tier,
      status: status,
      createdAt: at,
      detectedAt: at,
      sentAt: at,
      stripId: stripId,
      ack: ack,
    );

CareLink link(String patientId, String name) => CareLink(
      patientId: patientId,
      caregiverId: caregiverC,
      patientName: name,
      caregiverName: 'Carer',
      relation: null,
      priority: 1,
      activatedAt: null,
    );

/// The caregiver links, and a code for Add caregiver, without a server.
class FakeLinks extends Fake implements LinkService {
  FakeLinks([this.links = const []]);
  final List<CareLink> links;

  @override
  Stream<List<CareLink>> forCaregiver(String uid) => Stream.value(links);

  @override
  Stream<List<CareLink>> forPatient(String uid) =>
      Stream.value(const <CareLink>[]);

  @override
  Future<LinkCode> generate() async => LinkCode(
      code: '123456',
      expiresAt: DateTime.now().add(const Duration(minutes: 10)));
}

/// Recordings from a fake Firestore; the ECG itself without Storage.
class FakeHistory extends HistoryRepository {
  FakeHistory(FirebaseFirestore db, {super.auth}) : super(db: db);

  @override
  Future<EcgRecordingData> load(Recording r) async => EcgRecordingData(
        startedAt: r.startedAt,
        sampleRateHz: 250,
        uvPerLsb: 1.0,
        samples: Int16List(250 * 10),
      );
}

Future<void> addRecording(
  FakeFirebaseFirestore db,
  String uid,
  String id,
  String kind,
  DateTime startedAt,
) =>
    db.doc('users/$uid/recordings/$id').set({
      'kind': kind,
      'startedAt': Timestamp.fromDate(startedAt),
      'durationSec': kind == 'manual' ? 30 : 10,
      'storagePath': 'patients/$uid/recordings/$id.ecg',
      'avgHr': null,
      'saved': false,
      if (kind == 'example') 'exampleKind': 'PVC',
    });

/// The app's MaterialApp, in Arabic or English.
Widget app(Widget home, {bool ar = true, List<NavigatorObserver> observers = const []}) {
  final locale = Locale(ar ? 'ar' : 'en');
  return MaterialApp(
    navigatorObservers: observers,
    theme: munjiTheme(locale),
    locale: locale,
    supportedLocales: const [Locale('ar'), Locale('en')],
    localizationsDelegates: const [
      GlobalMaterialLocalizations.delegate,
      GlobalWidgetsLocalizations.delegate,
      GlobalCupertinoLocalizations.delegate,
    ],
    builder: (context, child) => Directionality(
      textDirection: ar ? TextDirection.rtl : TextDirection.ltr,
      child: child!,
    ),
    home: home,
  );
}

/// A phone-sized screen for the test.
void phone(WidgetTester w, [Size size = const Size(360, 740)]) {
  w.view.physicalSize = size;
  w.view.devicePixelRatio = 1;
  addTearDown(w.view.reset);
}

/// Frames for [ms] milliseconds, without waiting for animations that
/// never end (the pairing orb, the ECG line).
Future<void> settle(WidgetTester w, [int ms = 600]) async {
  for (var i = 0; i < ms ~/ 50; i++) {
    await w.pump(const Duration(milliseconds: 50));
  }
}

/// A fresh fake patch, and none left running for the next test.
Future<void> freshDevice() async => MunjiDevice.use(FakeMunjiDeviceService());

Future<void> endTest(WidgetTester w) async {
  await w.pumpWidget(const SizedBox());
  await freshDevice();
}

/// Counts the screens pushed (dialogs and sheets are not screens).
class PushCounter extends NavigatorObserver {
  int screens = 0;
  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (route is PageRoute && previousRoute != null) screens++;
  }
}

/// Events as the server writes them, in a fake Firestore.
Future<void> addEvent(FakeFirebaseFirestore db, String patientId, String id,
        String kind, String tier, DateTime at) =>
    db.doc('users/$patientId/events/$id').set({
      'kind': kind,
      'tier': tier,
      'status': 'sent',
      'createdAt': Timestamp.fromDate(at),
      'detectedAt': Timestamp.fromDate(at),
      'sentAt': Timestamp.fromDate(at),
    });

/// Home's battery tile (Device settings), whatever the battery shows.
Finder batteryTile() => find.byWidgetPredicate((w) =>
    w is Icon &&
    <IconData>[
      Icons.battery_charging_full_rounded,
      Icons.battery_unknown_rounded,
      Icons.battery_full_rounded,
      Icons.battery_5_bar_rounded,
      Icons.battery_3_bar_rounded,
      Icons.battery_1_bar_rounded,
    ].contains(w.icon));
