import 'package:flutter/material.dart' show IconData, Icons;

import '../services/sos_call.dart';
import 'sos_strings.dart';

/// Decides the colour and the advice. As in the event document's `tier`.
enum AlertTier {
  emergent,
  urgent,
  tech;

  static AlertTier? parse(Object? s) =>
      AlertTier.values.where((t) => t.name == s).firstOrNull;
}

/// The plain name of one kind of alert. `{name}` in a caregiver's text is
/// the patient's first name; without a caregiver's text, both see the
/// patient's.
class AlertKindText {
  const AlertKindText(this.tier, this.patientAr, this.patientEn,
      [this.caregiverAr, this.caregiverEn]);
  final AlertTier tier;
  final String patientAr, patientEn;
  final String? caregiverAr, caregiverEn;
}

const _checkPatchAr = 'لاصقة {name} تحتاج تتأكد منها';
const _checkPatchEn = "Check {name}'s patch";

const _vfvt = AlertKindText(
    AlertTier.emergent,
    'قراءة خطيرة في نبض القلب',
    'Dangerous heart reading',
    'نبض خطير يهدد الحياة',
    'Life-threatening heartbeat');

/// Every kind the decision layer can send, the two notices of the AI worker,
/// and the SOS. test/alerts_test.dart reads those files and fails when one
/// has a kind that is not here.
const alertKinds = <String, AlertKindText>{
  'VF/VT': _vfvt,
  'VF': _vfvt,
  'VT': _vfvt,
  'WCT': AlertKindText(AlertTier.emergent, 'نبض سريع وخطير',
      'Fast, dangerous heartbeat'),
  'asystole': AlertKindText(
      AlertTier.emergent,
      'قراءة خطيرة في نبض القلب',
      'Dangerous heart reading',
      'ما انرصد نبض لعدة ثواني',
      'No heartbeat detected for several seconds'),
  'profound_bradycardia': AlertKindText(
      AlertTier.emergent, 'نبض بطيء جدًا', 'Very slow heartbeat'),
  'sos': AlertKindText(
      AlertTier.emergent,
      'ضغطت زر الطوارئ',
      'You pressed the emergency button',
      'ضغط زر الطوارئ',
      'Emergency button pressed'),
  'pause': AlertKindText(AlertTier.urgent, 'توقف قصير في النبض',
      'Short pause in heartbeat'),
  'sustained_bradycardia':
      AlertKindText(AlertTier.urgent, 'نبض بطيء', 'Slow heartbeat'),
  'sustained_tachycardia':
      AlertKindText(AlertTier.urgent, 'نبض سريع', 'Fast heartbeat'),
  'AF/AFL': AlertKindText(
      AlertTier.urgent, 'نبض غير منتظم', 'Irregular heartbeat'),
  'fast_narrow': AlertKindText(
      AlertTier.urgent, 'نبض سريع مفاجئ', 'Sudden fast heartbeat'),
  'check_patch': AlertKindText(
      AlertTier.tech,
      'تأكد من اللاصقة وقرّب جوالك',
      'Check your patch and keep your phone close',
      _checkPatchAr,
      _checkPatchEn),
  'poor_signal': AlertKindText(
      AlertTier.tech,
      'الإشارة مو واضحة، ثبّت اللاصقة',
      'Unclear signal, press the patch on',
      _checkPatchAr,
      _checkPatchEn),
  'small_signal': AlertKindText(
      AlertTier.tech,
      'الإشارة ضعيفة، عدّل مكان اللاصقة',
      'Weak signal, move the patch',
      _checkPatchAr,
      _checkPatchEn),
  'small_signal_persistent': AlertKindText(AlertTier.tech,
      'الإشارة للحين ضعيفة', 'Signal is still weak', _checkPatchAr, _checkPatchEn),
  'monitoring_restart': AlertKindText(
      AlertTier.tech,
      'المراقبة وقفت لحظة وبترجع',
      'Monitoring paused, restarting',
      'مراقبة {name} وقفت لحظة وبترجع',
      "{name}'s monitoring paused, restarting"),
  'monitoring_stopped': AlertKindText(
      AlertTier.tech,
      'المراقبة وقفت، افتح التطبيق',
      'Monitoring stopped, open the app',
      'مراقبة {name} وقفت، خله يفتح التطبيق',
      "{name}'s monitoring stopped, ask them to open the app"),
};

/// A kind this version of the app does not know.
const _unknown = {
  AlertTier.emergent: AlertKindText(AlertTier.emergent,
      'قراءة خطيرة في نبض القلب', 'Dangerous heart reading'),
  AlertTier.urgent: AlertKindText(AlertTier.urgent,
      'قراءة في نبض القلب تحتاج انتباه', 'A heart reading that needs attention'),
  AlertTier.tech: AlertKindText(AlertTier.tech, 'تأكد من اللاصقة',
      'Check your patch', _checkPatchAr, _checkPatchEn),
};

/// Every text of the alert screens.
class AlertStrings {
  const AlertStrings(this.ar);
  final bool ar;

  String _(String a, String e) => ar ? a : e;

  static AlertKindText _kind(String kind, AlertTier tier) =>
      alertKinds[kind] ?? _unknown[tier]!;

  String forPatient(String kind, AlertTier tier) {
    final k = _kind(kind, tier);
    return _(k.patientAr, k.patientEn);
  }

  String forCaregiver(String kind, AlertTier tier, String firstName) {
    final k = _kind(kind, tier);
    return _(k.caregiverAr ?? k.patientAr, k.caregiverEn ?? k.patientEn)
        .replaceAll('{name}', patientOr(firstName));
  }

  String patientOr(String firstName) =>
      firstName.isEmpty ? _('المريض', 'the patient') : firstName;

  /// "الساعة 3:05 م", with the day unless it is today.
  String when(DateTime at, {DateTime? now}) => SosStrings(ar).when(at, now: now);

  // ---------------------------------------------------------- the patient

  /// This and [symptoms] must never mention medicines, as for
  /// SosStrings.guidance.
  String get attention => _(
      'قراءات قلبك تحتاج انتباه', 'Your heart readings need attention');
  String get sitDown =>
      _('اجلس في أقرب مكان', 'Sit down where you are');

  /// Sources, in plain words:
  /// - American Heart Association, Warning Signs of a Heart Attack
  ///   (heart.org).
  /// - Dizziness, about to faint: Mayo Clinic, Heart attack symptoms
  ///   (mayoclinic.org), "feel like you might pass out".
  /// - The last one: AHA/ASA, F.A.S.T. warning signs of a stroke
  ///   (stroke.org).
  List<(IconData, String)> get symptoms => [
        (
          Icons.monitor_heart_outlined,
          _('ألم أو ضغط في الصدر', 'Chest pain or pressure')
        ),
        (
          Icons.personal_injury_outlined,
          _('ألم في الذراع أو الظهر أو الرقبة أو الفك',
              'Pain in the arm, back, neck or jaw')
        ),
        (Icons.air_rounded, _('ضيق في التنفس', 'Shortness of breath')),
        (
          Icons.cyclone_outlined,
          _('دوخة، أو إحساس إنك بيغمى عليك',
              'Dizziness, or feeling about to faint')
        ),
        (
          Icons.favorite_border_rounded,
          _('نبض سريع أو غير منتظم', 'Rapid or irregular heartbeat')
        ),
        (Icons.sick_outlined, _('تعرق بارد أو غثيان', 'Cold sweat or nausea')),
        (
          Icons.accessibility_new_outlined,
          _('ضعف مفاجئ في جهة من الجسم، أو صعوبة في الكلام',
              'Sudden weakness on one side, or trouble speaking')
        ),
      ];

  /// The notification while the app is not on the screen.
  String get notification => _('قراءات قلبك تحتاج انتباه، افتح منجي',
      'Your heart readings need attention, open Munji');
  String get appName => _('منجي', 'Munji');

  /// The channel's name in the phone's notification settings.
  String get channel => _('تنبيهات القلب', 'Heart alerts');

  /// The channel of the patient's device notices (check_patch).
  String get deviceChannel => _('تنبيهات الجهاز', 'Device alerts');

  String get feelAny =>
      _('تحس بأي من هذي؟', 'Do you feel any of these?');
  String get haveSymptoms => _('عندي أعراض', 'I have symptoms');
  String get imFine => _('أنا بخير', 'I am fine');
  String secondsLeft(int s) => _('بننبه مرافقيك بعد $s ث لو ما جاوبت',
      'We alert your caregivers in $s s if you do not answer');
  String get second => _('ثانية', 'seconds');
  String get sendingAnswer => _('نرسل جوابك', 'Sending your answer');
  String get okTitle => _('تمام', 'All right');
  String get okBody => _(
      'بنبلغ مرافقك إن القراءات مو مثالية وإنك بخير. لو حسيت بشي، اضغط طوارئ.',
      'We will tell your caregiver that the readings are not ideal and that '
          'you are fine. If you feel anything, press Emergency.');
  String get done => _('رجوع', 'Back');

  // ------------------------------------------- the patient's past alerts

  String get myPastAlerts => _('تنبيهاتي السابقة', 'My past alerts');
  String get myPastAlertsSub =>
      _('وش صار في كل تنبيه', 'What happened at each alert');
  String get noPastAlerts =>
      _('ما عندك تنبيهات سابقة', 'You have no past alerts');
  String get pastAlert => _('تنبيه سابق', 'Past alert');
  String get youSaidFine => _('قلت إنك بخير', 'You said you were fine');
  String tookYourAlert(String name, DateTime? at) {
    final time = at == null ? '' : ' ${when(at)}';
    return _('${_someone(name)} استلم التنبيه$time',
        '${_someone(name)} took it$time');
  }

  String get askingYou => _('ننتظر جوابك', 'Waiting for your answer');
  String get nobodyTookYours =>
      _('ما استلمه أحد من مرافقيك', 'None of your caregivers took it');

  // -------------------------------------------------------- the caregiver

  String get title => _('التنبيهات', 'Alerts');

  /// One patient's list, from that patient's screen.
  String alertsOf(String firstName) =>
      _('تنبيهات ${patientOr(firstName)}', 'Alerts: ${patientOr(firstName)}');
  String get patientAlertsSub =>
      _('تنبيهاته، الأحدث أولًا', 'Their alerts, newest first');
  String get open => _('مفتوحة', 'Open');
  String get earlier => _('سابقة', 'Earlier');
  String get none => _('ما فيه تنبيهات', 'No alerts');
  String get noPatient =>
      _('ما عندك مريض مربوط', 'You are not linked to a patient');
  String get loadFailed => _('تعذّر التحميل. تأكد من اتصالك بالإنترنت.',
      'Could not load. Check your connection.');
  String loadFailedFor(String firstName) => _(
      'ما قدرنا نحمّل تنبيهات ${patientOr(firstName)}. نحاول من جديد.',
      'Could not load the alerts of ${patientOr(firstName)}. Trying again.');
  String get gone =>
      _('ما قدرنا نلقى هالتنبيه', 'We could not find this alert');

  String get noAck => _('ما استلمه أحد للحين', 'Nobody has taken it yet');
  String get noReply =>
      _('ما رد أحد على هالتنبيه', 'Nobody answered this alert');
  String get waitingPatient => _('ننتظر جواب المريض', 'Waiting for the patient');
  String acked(String name, DateTime? at, {required bool me}) {
    final time = at == null ? '' : ' ${when(at)}';
    return me
        ? _('استلمته أنت$time', 'You took it$time')
        : _('${_someone(name)} استلم$time', '${_someone(name)} took it$time');
  }

  String ackedBefore(String name) => _('سبقك ${_someone(name)} واستلم التنبيه',
      '${_someone(name)} took the alert before you');
  String get onMyWay => _('استلمت، أنا في الطريق', 'Got it, I am on my way');

  String get askAmbulance =>
      _('هل اتصلت بالإسعاف؟', 'Did you call the ambulance?');
  String get yes => _('نعم', 'Yes');
  String get no => _('لا', 'No');
  String ambulance(String name, {required bool called, required bool me}) {
    if (me) {
      return called
          ? _('قلت إنك اتصلت بالإسعاف', 'You said you called the ambulance')
          : _('قلت إنك ما اتصلت بالإسعاف',
              'You said you did not call the ambulance');
    }
    final who = _someone(name);
    return called
        ? _('$who اتصل بالإسعاف', '$who called the ambulance')
        : _('$who قال إنه ما اتصل بالإسعاف',
            '$who said they did not call the ambulance');
  }

  String _someone(String name) =>
      name.isEmpty ? _('أحد المرافقين', 'A caregiver') : name;

  /// What to do, by tier. Nothing for a device notice.
  String? advice(AlertTier tier) => switch (tier) {
        AlertTier.emergent => _('اتصل بالإسعاف $ambulanceNumber فورًا',
            'Call the ambulance $ambulanceNumber now'),
        AlertTier.urgent => _('ننصح بمراجعة أقرب مستشفى',
            'We advise going to the nearest hospital'),
        AlertTier.tech => null,
      };

  String get patientOk => _(
      'القراءات مو مثالية، والمريض يقول إنه بخير. تطمن عليه.',
      'The readings are not ideal, and the patient says they are fine. '
          'Check on them.');
  String get actionFailed => _('ما وصل. تأكد من الإنترنت وجرّب مرة ثانية.',
      'That did not go through. Check your connection and try again.');
  String get retry => _('إعادة المحاولة', 'Try again');

  /// The alert's ECG, for the caregiver.
  String get stripButton => _('تخطيط القلب وقت التنبيه', 'ECG at the alert');
  String get stripComing => _('التخطيط لسا ما وصل، بيطلع هنا أول ما يوصل',
      'The ECG has not arrived yet. It will show here when it does.');
  String get stripFailed =>
      _('ما قدرنا نفتح التخطيط، حاول مرة ثانية', 'Could not open the ECG. Try again.');

  // -------------------------------------------------------- both

  String get dnd => _('لا تشغل وضع عدم الإزعاج، عشان توصلك تنبيهات منجي.',
      'Keep Do Not Disturb off, so that Munji alerts reach you.');
  String get gotIt => _('فهمت', 'Got it');
}

/// The first name alone, with the names that are written as two words kept
/// whole ("عبد الله", "أبو بكر").
String firstNameOf(String fullName) {
  final parts = fullName.trim().split(RegExp(r'\s+'));
  const joined = {'عبد', 'أبو', 'ابو', 'أم', 'ام'};
  return parts.length > 1 && joined.contains(parts.first)
      ? '${parts[0]} ${parts[1]}'
      : parts.first;
}
