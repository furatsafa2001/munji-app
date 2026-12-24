import 'package:flutter/material.dart' show IconData, Icons;

import '../services/sos_call.dart';

/// Every text of the SOS button and its screens.
class SosStrings {
  const SosStrings(this.ar);
  final bool ar;

  String _(String a, String e) => ar ? a : e;

  /// What to do while waiting for the ambulance.
  ///
  /// Sources, in plain words:
  /// - Sit or lie down: British Heart Foundation, Heart attack (bhf.org.uk),
  ///   for sitting; NHS Scotland Heart Manual, as below, for lying down.
  /// - Do not drive: Mayo Clinic, Heart attack symptoms: Know what's a medical
  ///   emergency (mayoclinic.org).
  /// - Unlock the door: NHS Scotland Heart Manual, If you think you may be
  ///   having another heart attack (heartmanual.scot.nhs.uk).
  /// - Keep the phone: the team's own decision, so that the ambulance or a
  ///   caregiver can call.
  ///
  /// It must never mention medicines, not even the aspirin these sources
  /// mention: we have no doctor to check who must not take it.
  List<(IconData, String)> get guidance => [
        (Icons.chair_outlined, _('اجلس أو استلق', 'Sit or lie down')),
        (
          Icons.directions_car_outlined,
          _('لا تسوق بنفسك', 'Do not drive yourself')
        ),
        (
          Icons.door_front_door_outlined,
          _('افتح الباب لو تقدر', 'Unlock the door if you can')
        ),
        (
          Icons.smartphone_outlined,
          _('خل الجوال جنبك', 'Keep your phone next to you')
        ),
      ];

  String get button => _('طوارئ', 'Emergency');
  String get buttonLabel => _('زر الطوارئ SOS', 'SOS emergency button');
  String get unsent => _('تنبيه الطوارئ ما وصل للحين، نحاول من جديد',
      'Your emergency alert is not through yet, trying again');

  /// Says the day unless it is today: the patient may open the app days
  /// later. [now] is for tests.
  String expired(DateTime at, {DateTime? now}) {
    final w = when(at, now: now);
    return _('تنبيه الطوارئ $w ما وصل لمرافقيك',
        'Your emergency alert $w did not reach your caregivers');
  }

  /// The time, with the day unless it is today.
  String when(DateTime at, {DateTime? now}) {
    final h = at.hour % 12 == 0 ? 12 : at.hour % 12;
    final time = '$h:${at.minute.toString().padLeft(2, '0')} '
        '${at.hour < 12 ? _('ص', 'AM') : _('م', 'PM')}';
    final n = now ?? DateTime.now();
    final day = DateTime(at.year, at.month, at.day);
    final date = '${at.day} ${(ar ? _monthsAr : _monthsEn)[at.month - 1]} ${at.year}';
    return day == DateTime(n.year, n.month, n.day)
        ? _('الساعة $time', 'at $time')
        : day == DateTime(n.year, n.month, n.day - 1)
            ? _('أمس الساعة $time', 'yesterday at $time')
            : _('يوم $date الساعة $time', 'on $date at $time');
  }

  static const _monthsAr = [
    'يناير', 'فبراير', 'مارس', 'أبريل', 'مايو', 'يونيو', //
    'يوليو', 'أغسطس', 'سبتمبر', 'أكتوبر', 'نوفمبر', 'ديسمبر',
  ];
  static const _monthsEn = [
    'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', //
    'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
  ];

  String get countdownTitle => _('بنتصل بالإسعاف وننبه مرافقيك',
      'Calling the ambulance and alerting your caregivers');
  String get countdownSub => _('اضغط إلغاء لو ضغطت بالغلط',
      'Press Cancel if this was a mistake');
  String get cancel => _('إلغاء', 'Cancel');

  String get afterTitle => _('الطوارئ', 'Emergency');
  String get sending => _('جاري تنبيه مرافقيك', 'Alerting your caregivers');
  String get sent => _('تم تنبيه مرافقيك', 'Your caregivers were alerted');
  String get waiting => _('ننتظر واحد منهم يستلم',
      'Waiting for one of them to take it');
  String get stepSent => _('انرسل التنبيه', 'The alert was sent');
  String get stepTaken => _('مرافق يستلم', 'A caregiver takes it');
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
