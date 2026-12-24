import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:permission_handler/permission_handler.dart';

import 'l10n/alert_strings.dart';
import 'screens/caregiver_alerts_screen.dart';
import 'screens/patient_alert_screen.dart';
import 'services/alert_service.dart';
import 'services/link_service.dart';
import 'services/sos_service.dart';
import 'theme/munji_theme.dart';
import 'widgets/dnd_card.dart';
import 'widgets/munji_widgets.dart';

/// The alert screens with made-up data, to look at without a server:
///
///   flutter run --profile --dart-define=MUNJI_ALERT_DEMO=true
///
/// Off unless asked for, and never in a release build, whatever it is built
/// with: someone could take a made-up alert for a real one. It does not
/// start Firebase, and its ambulance button calls nobody.
const bool alertDemo =
    bool.fromEnvironment('MUNJI_ALERT_DEMO') && !kReleaseMode;

const _me = 'demo-caregiver';
const _patientA = 'demo-patient-a';
const _patientB = 'demo-patient-b';

/// Everything the server and the outbox would do, in memory.
class _DemoServer implements AlertEvents, AlertActions, PatientAlertFeed {
  final _changes = StreamController<void>.broadcast();
  final _feed = StreamController<PatientAlert>.broadcast();
  final _docs = <String, AlertEvent>{};
  int _count = 0;

  /// The next answer of the patient comes too late.
  bool late = false;

  /// Alerts another caregiver takes a moment before this one does.
  final _taken = {'race'};

  void reset() {
    final now = DateTime.now();
    AlertEvent event(
      String id,
      String patient,
      String kind,
      Duration age, {
      String status = 'sent',
      AlertAck? ack,
      AlertAmbulance? ambulance,
    }) =>
        AlertEvent(
          eventId: id,
          patientId: patient,
          kind: kind,
          tier: alertKinds[kind]!.tier,
          status: status,
          createdAt: now.subtract(age),
          ack: ack,
          ambulance: ambulance,
        );
    _docs.clear();
    for (final e in [
      // the ambulance question comes 20 s after the demo starts
      event('new', _patientA, 'VF/VT', const Duration(seconds: 40)),
      event('race', _patientB, 'sustained_tachycardia',
          const Duration(minutes: 3)),
      event('taken', _patientA, 'sos', const Duration(minutes: 12),
          status: 'acknowledged',
          ack: AlertAck(
              by: 'other',
              byName: 'سارة',
              at: now.subtract(const Duration(minutes: 10))),
          ambulance: const AlertAmbulance(
              called: false, by: 'other', byName: 'سارة')),
      event('nobody', _patientB, 'AF/AFL', const Duration(hours: 2)),
      event('fine', _patientA, 'pause', const Duration(hours: 5),
          status: 'patient_ok'),
      event('patch', _patientB, 'check_patch', const Duration(hours: 7),
          status: 'closed'),
      event('stopped', _patientA, 'monitoring_stopped',
          const Duration(hours: 26),
          status: 'closed'),
    ]) {
      _docs[e.eventId] = e;
    }
    _changes.add(null);
  }

  void raise(String kind) => _feed.add(PatientAlert(
        eventId: 'demo-${_count++}',
        patientId: _patientA,
        kind: kind,
        tier: alertKinds[kind]!.tier,
        detectedAt: DateTime.now(),
      ));

  Stream<T> _watch<T>(T Function() read) async* {
    yield read();
    yield* _changes.stream.map((_) => read());
  }

  Stream<List<CareLink>> links() => Stream.value([
        for (final (id, name) in [(_patientA, 'خالد'), (_patientB, 'نورة')])
          CareLink(
              patientId: id,
              caregiverId: _me,
              patientName: name,
              caregiverName: '',
              relation: null,
              priority: 1,
              activatedAt: null),
      ]);

  @override
  Stream<List<AlertEvent>> latest(String patientId) => _watch(() => [
        for (final e in _docs.values)
          if (e.patientId == patientId) e
      ]);

  @override
  Stream<AlertEvent?> one(String patientId, String eventId) =>
      _watch(() => _docs[eventId]);

  static Future<void> _wait() =>
      Future<void>.delayed(const Duration(milliseconds: 600));

  @override
  Future<AlertReply> patientAnswer(String eventId, PatientAnswer answer) async {
    await _wait();
    final ok = answer == PatientAnswer.ok && !late;
    late = false;
    return AlertReply(status: ok ? 'patient_ok' : 'sent');
  }

  Future<AlertReply> _reply(String eventId, AlertReply r) async {
    await _wait();
    _docs[eventId] = _docs[eventId]!.withReply(r);
    _changes.add(null);
    return r;
  }

  @override
  Future<AlertReply> ack(String patientId, String eventId) => _reply(
      eventId,
      AlertReply(
          status: 'acknowledged',
          ack: _taken.contains(eventId)
              ? AlertAck(by: 'other', byName: 'سارة', at: DateTime.now())
              : AlertAck(by: _me, at: DateTime.now())));

  @override
  Future<AlertReply> ambulance(String patientId, String eventId,
          {required bool called}) =>
      _reply(eventId,
          AlertReply(ambulance: AlertAmbulance(called: called, by: _me)));

  @override
  Stream<PatientAlert> alerts(String patientId) => _feed.stream;

  @override
  ValueListenable<SosSendState> stateOf(String eventId) =>
      ValueNotifier(SosSendState.sent);
}

/// What the patient's screen reads about an alert: a caregiver takes it
/// after a few seconds.
class _DemoWatch implements SosWatch {
  @override
  Stream<SosAck?> ack(SosAlert a) async* {
    await Future<void>.delayed(const Duration(seconds: 6));
    yield SosAck('سارة', at: DateTime.now());
  }

  @override
  Stream<bool?> hasCaregiver(String patientId) => Stream.value(true);

  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class AlertDemoApp extends StatefulWidget {
  const AlertDemoApp({super.key});

  @override
  State<AlertDemoApp> createState() => _AlertDemoAppState();
}

class _AlertDemoAppState extends State<AlertDemoApp> {
  final _server = _DemoServer()..reset();
  final _messages = GlobalKey<ScaffoldMessengerState>();
  bool _ar = true;

  @override
  void initState() {
    super.initState();
    PatientAlertFeed.instance = _server;
    AlertActions.instance = _server;
  }

  Future<bool> _call() async {
    _messages.currentState?.showSnackBar(SnackBar(
        content: Text(_ar
            ? 'تجربة: في التطبيق تنفتح شاشة الاتصال هنا'
            : 'Demo: the app opens the call screen here')));
    return true;
  }

  @override
  Widget build(BuildContext context) {
    final locale = Locale(_ar ? 'ar' : 'en');
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: munjiTheme(locale),
      locale: locale,
      supportedLocales: const [Locale('ar'), Locale('en')],
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      scaffoldMessengerKey: _messages,
      home: PatientAlertHost(
        patientId: _patientA,
        isArabic: _ar,
        call: _call,
        watch: _DemoWatch(),
        child: _DemoMenu(
          isArabic: _ar,
          server: _server,
          call: _call,
          onLanguage: () => setState(() => _ar = !_ar),
        ),
      ),
    );
  }
}

class _DemoMenu extends StatelessWidget {
  const _DemoMenu({
    required this.isArabic,
    required this.server,
    required this.call,
    required this.onLanguage,
  });

  final bool isArabic;
  final _DemoServer server;
  final Future<bool> Function() call;
  final VoidCallback onLanguage;

  @override
  Widget build(BuildContext context) {
    final ar = isArabic;
    void openList() => Navigator.of(context).push(MaterialPageRoute<void>(
          builder: (_) => CaregiverAlertsScreen(
            isArabic: ar,
            uid: _me,
            links: server.links,
            events: server,
            call: call,
          ),
        ));

    Widget row(IconData icon, String a, String e, VoidCallback onTap,
            [PillTone tone = PillTone.info]) =>
        Padding(
          padding: const EdgeInsets.only(bottom: MunjiSpace.sm),
          child:
              MunjiRow(icon: icon, title: ar ? a : e, onTap: onTap, tone: tone),
        );

    return Scaffold(
      backgroundColor: MunjiColors.bg,
      appBar: AppBar(
        backgroundColor: MunjiColors.bg,
        title: Text(ar ? 'وضع تجريبي: بيانات وهمية' : 'Demo: made-up data',
            style: MunjiText.h3),
        actions: [
          TextButton(onPressed: onLanguage, child: Text(ar ? 'English' : 'عربي')),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(MunjiSpace.lg),
        children: [
          MunjiSectionLabel(ar ? 'المريض' : 'Patient'),
          row(Icons.help_outline_rounded, 'سؤال الأعراض', 'Symptom question',
              () => server.raise('sustained_bradycardia')),
          row(Icons.timer_off_outlined, 'سؤال الأعراض، والجواب يوصل متأخر',
              'Symptom question, the answer is too late', () {
            server.late = true;
            server.raise('AF/AFL');
          }),
          row(Icons.emergency_rounded, 'تنبيه طارئ من الذكاء',
              'Emergent alert of the AI', () => server.raise('VF/VT'),
              PillTone.critical),
          // iOS stops an app a few seconds after it leaves the screen.
          row(Icons.notifications_active_outlined,
              'سؤال بعد 5 ثواني: اقفل الشاشة الحين',
              'Question in 5 seconds: lock the screen now', () async {
            await Permission.notification.request();
            await Future<void>.delayed(const Duration(seconds: 5));
            server.raise('pause');
          }),
          const SizedBox(height: MunjiSpace.lg),
          MunjiSectionLabel(ar ? 'المرافق' : 'Caregiver'),
          row(Icons.notifications_none_rounded, 'قائمة التنبيهات',
              'List of alerts', openList),
          row(Icons.open_in_new_rounded, 'فتح تنبيه من إشعار',
              'Alert opened from a notification', () {
            openAlert(_patientA, 'new');
            openList();
          }),
          row(Icons.restart_alt_rounded, 'رجّع البيانات من البداية',
              'Start the data over', server.reset),
          const SizedBox(height: MunjiSpace.lg),
          MunjiSectionLabel(ar ? 'بطاقة عدم الإزعاج' : 'Do Not Disturb card'),
          DndCard(isArabic: ar),
        ],
      ),
    );
  }
}
