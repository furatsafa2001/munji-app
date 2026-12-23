import '../services/sos_call.dart';

/// Every text of the SOS button and its screens.
class SosStrings {
  const SosStrings(this.ar);
  final bool ar;

  String _(String a, String e) => ar ? a : e;

  /// What to do while waiting for the ambulance.
  ///
  /// NOT YET APPROVED: the client (a physician) must approve this wording
  /// before delivery. It must never mention medicines.
  List<String> get guidance => ar
      ? const [
          'اجلس أو استلق',
          'لا تسوق بنفسك',
          'افتح الباب لو تقدر',
          'خل الجوال جنبك',
        ]
      : const [
          'Sit or lie down',
          'Do not drive yourself',
          'Unlock the door if you can',
          'Keep your phone next to you',
        ];

  String get button => _('طوارئ', 'Emergency');
  String get buttonLabel => _('زر الطوارئ SOS', 'SOS emergency button');
  String get unsent => _('تنبيه الطوارئ ما وصل للحين، نحاول من جديد',
      'Your emergency alert is not through yet, trying again');

  String expired(DateTime at) {
    final h = at.hour % 12 == 0 ? 12 : at.hour % 12;
    final time = '$h:${at.minute.toString().padLeft(2, '0')} '
        '${at.hour < 12 ? _('ص', 'AM') : _('م', 'PM')}';
    return _('تنبيه الطوارئ الساعة $time ما وصل لمرافقيك',
        'Your emergency alert at $time did not reach your caregivers');
  }

  String get countdownTitle => _('بنتصل بالإسعاف وننبه مرافقيك',
      'Calling the ambulance and alerting your caregivers');
  String get countdownSub => _('اضغط إلغاء لو ضغطت بالغلط',
      'Press Cancel if this was a mistake');
  String get cancel => _('إلغاء', 'Cancel');

  String get afterTitle => _('الطوارئ', 'Emergency');
  String get sending => _('جاري تنبيه مرافقيك', 'Alerting your caregivers');
  String get sent => _('تم تنبيه مرافقيك', 'Your caregivers were alerted');
  String get failed => _('ما قدرنا ننبه مرافقيك للحين، نحاول من جديد',
      'We could not alert your caregivers yet, trying again');
  String get noCaregiver =>
      _('ما عندك مرافق مربوط', 'You have no linked caregiver');
  String acked(String name) => name.isEmpty
      ? _('مرافقك استلم التنبيه', 'Your caregiver got the alert')
      : _('$name استلم التنبيه', '$name got the alert');

  String get call => _('اتصل بالإسعاف $ambulanceNumber',
      'Call the ambulance $ambulanceNumber');
  String get callFailed => _(
      'ما انفتحت شاشة الاتصال. اتصل على $ambulanceNumber بنفسك.',
      'The call screen did not open. Dial $ambulanceNumber yourself.');
  String get guidanceTitle => _('وأنت تنتظر', 'While you wait');
  String get close => _('رجوع', 'Back');
}
