import 'dart:async';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:timezone/timezone.dart' as tz;

import '../services/account_service.dart';
import '../services/med_alarms.dart';
import '../services/med_doses.dart';
import '../services/med_reminders.dart';
import '../theme/munji_theme.dart';
import '../widgets/munji_widgets.dart';
import '../widgets/open_screen.dart';

/// "8:05 ص" / "8:05 AM".
String medTimeText(int hour, int minute, bool ar) {
  final h = hour % 12 == 0 ? 12 : hour % 12;
  final half = hour < 12 ? (ar ? 'ص' : 'AM') : (ar ? 'م' : 'PM');
  return '$h:${minute.toString().padLeft(2, '0')} $half';
}

String _alarmTime(MedAlarm a, bool ar) {
  final t = a.time;
  return t == null ? a.timeLocal : medTimeText(t.hour, t.minute, ar);
}

/// Index 0 is Sunday, as stored.
const _daysAr = ['الأحد', 'الاثنين', 'الثلاثاء', 'الأربعاء', 'الخميس', 'الجمعة', 'السبت'];
const _daysEn = ['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'];

String medDaysText(List<int> days, bool ar) {
  if (days.length == 7) return ar ? 'كل الأيام' : 'Every day';
  final names = ar ? _daysAr : _daysEn;
  return days.map((d) => names[d]).join(ar ? '، ' : ', ');
}

/// How long to wait for the server before trusting the phone's own copy:
/// Firestore keeps the change and sends it when the connection is back.
const _serverWait = Duration(seconds: 6);

/// The medicines of one patient: their own tab, or opened by a linked
/// caregiver ([patientId] set). Both add, change and delete the same list;
/// the reminders ring on the patient's phone only.
class MedsScreen extends StatefulWidget {
  const MedsScreen({
    super.key,
    required this.isArabic,
    this.patientId,
    this.fullName = '',
    this.repository,
    this.uid,
    this.showBack = false,
    this.doses,
    this.zone,
    this.now,
  });

  final bool isArabic;

  /// Null for the patient's own tab.
  final String? patientId;
  final String fullName;

  /// For tests; the app uses Firestore and the signed-in user.
  final MedAlarmRepository? repository;
  final String? uid;

  /// The patient's own list opened as a page (MedsOpener): a back button.
  final bool showBack;

  /// For tests: the dose records, the patient's clock and the time. The app
  /// finds the clock out (med_doses.dart, patientZone).
  final MedDoseRepository? doses;
  final tz.Location? zone;
  final DateTime Function()? now;

  @override
  State<MedsScreen> createState() => _MedsScreenState();
}

class _MedsScreenState extends State<MedsScreen> {
  late final MedAlarmRepository _repo = widget.repository ?? MedAlarmRepository();
  late final String _uid = widget.uid ?? FirebaseAuth.instance.currentUser!.uid;
  late Stream<List<MedAlarm>> _meds = _repo.watch(_patientId);
  late final MedDoseRepository _doses =
      widget.doses ?? MedDoseRepository(db: _repo.db);

  // Asked once per run; after a "no" the notice on this screen remains.
  static bool _askedExact = false;

  bool get ar => widget.isArabic;
  bool get _own => widget.patientId == null;
  String get _patientId => widget.patientId ?? _uid;
  bool get _back => !_own || widget.showBack;

  // Today's doses: on the patient's clock, again each minute.
  tz.Location? _zone;
  Timer? _tick;
  Stream<Map<String, DateTime>>? _taken;
  int? _takenDay;
  final _taking = <String>{};

  @override
  void initState() {
    super.initState();
    _zone = widget.zone;
    if (_zone == null) {
      patientZone(patientId: _patientId, own: _own, db: _repo.db).then((z) {
        if (mounted) setState(() => _zone = z);
      });
    }
    _tick = Timer.periodic(const Duration(minutes: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  tz.TZDateTime? get _local {
    final z = _zone;
    return z == null ? null : tz.TZDateTime.from((widget.now ?? DateTime.now)(), z);
  }

  Stream<Map<String, DateTime>> _takenOn(tz.TZDateTime now) {
    final day = now.year * 10000 + now.month * 100 + now.day;
    if (_taken == null || _takenDay != day) {
      _takenDay = day;
      _taken = _doses.taken(
          _patientId,
          tz.TZDateTime(now.location, now.year, now.month, now.day),
          tz.TZDateTime(now.location, now.year, now.month, now.day + 1));
    }
    return _taken!;
  }

  Future<void> _markTaken(TodayDose d) async {
    if (!_taking.add(d.id)) return;
    setState(() {});
    try {
      await _doses.markTaken(
          patientId: _patientId,
          medKey: d.alarm.medKey,
          at: d.at,
          uid: _uid,
          role: _own ? 'patient' : 'caregiver');
      _say(ar ? 'انسجلت' : 'Marked as taken');
    } catch (e) {
      _say(authErrorMessage(e, ar));
    } finally {
      _taking.remove(d.id);
      if (mounted) setState(() {});
    }
  }

  void _say(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(text, style: const TextStyle(fontSize: 15))));
  }

  Future<void> _open([MedAlarm? alarm]) async {
    final added = await openScreen<bool>(
      context,
      (_) => MedFormScreen(
        isArabic: ar,
        repository: _repo,
        patientId: _patientId,
        uid: _uid,
        role: _own ? 'patient' : 'caregiver',
        alarm: alarm,
      ),
    );
    if (added == true && _own && mounted) await _askPermissions();
  }

  Future<void> _askPermissions() async {
    final reminders = MedReminders.instance;
    if (!await reminders.askNotifications()) return; // the notice stays up
    if (_askedExact || await reminders.canBeExact()) return;
    _askedExact = true;
    if (!mounted) return;
    final open = await showDialog<bool>(
      context: context,
      builder: (ctx) => _MedDialog(
        title: ar ? 'التذكير في وقته بالضبط' : 'Reminders right on time',
        body: ar
            ? 'حتى يصلك التذكير في وقته بالضبط، اسمح لمنجي بـ "المنبهات والتذكيرات" من الإعدادات. بدونها قد يتأخر التذكير قليلًا.'
            : 'To be reminded exactly on time, allow "Alarms & reminders" for Munji in settings. Without it a reminder may come a little late.',
        no: ar ? 'ليس الآن' : 'Not now',
        yes: ar ? 'افتح الإعدادات' : 'Open settings',
      ),
    );
    if (open == true) {
      await reminders.askExact();
    } else {
      _say(ar ? 'سيعمل التذكير، لكنه قد يتأخر قليلًا.' : 'Reminders are on, but may come a little late.');
    }
  }

  Future<void> _toggle(MedAlarm a, bool on) async {
    try {
      // The list changes at once from the phone's copy, so do not wait.
      await _repo.setEnabled(a, uid: _uid, enabled: on);
    } catch (e) {
      _say(authErrorMessage(e, ar));
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: MunjiColors.bg,
      body: SafeArea(
        bottom: _back,
        child: StreamBuilder<List<MedAlarm>>(
          stream: _meds,
          builder: (context, snap) => ListView(
            padding: const EdgeInsets.fromLTRB(
                MunjiSpace.lg, MunjiSpace.md, MunjiSpace.lg, MunjiSpace.xxl),
            children: [
              Row(
                children: [
                  if (_back)
                    IconButton(
                      onPressed: () => Navigator.of(context).maybePop(),
                      icon: const BackButtonIcon(),
                      color: MunjiColors.ink,
                    ),
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: MunjiSpace.xs),
                      child: Text(
                        _own
                            ? (ar ? 'الأدوية' : 'Medicines')
                            : '${ar ? 'الأدوية' : 'Medicines'} · ${widget.fullName}',
                        style: MunjiText.h1,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ),
                ],
              ),
              if (!_own) ...[
                const SizedBox(height: MunjiSpace.sm),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: MunjiSpace.xs),
                  child: Text(
                    ar
                        ? 'التذكير يصل إلى جوال المريض، وليس إلى جوالك. إذا كان تطبيقه مغلقًا، يُجدول الدواء الجديد عندما يفتحه.'
                        : 'Reminders ring on the patient\'s phone, not yours. If their app is closed, a new medicine is scheduled when they open it.',
                    style: MunjiText.body.copyWith(color: MunjiColors.slate),
                  ),
                ),
              ],
              const SizedBox(height: MunjiSpace.lg),
              ..._content(snap),
            ],
          ),
        ),
      ),
    );
  }

  List<Widget> _content(AsyncSnapshot<List<MedAlarm>> snap) {
    if (snap.hasError) {
      return [
        MedNotice(ar
            ? 'تعذّر تحميل الأدوية. تأكد من اتصالك بالإنترنت.'
            : 'Could not load the medicines. Check your internet connection.'),
        const SizedBox(height: MunjiSpace.md),
        ElevatedButton(
          onPressed: () => setState(() => _meds = _repo.watch(_patientId)),
          child: Text(ar ? 'إعادة المحاولة' : 'Try again'),
        ),
      ];
    }
    final meds = snap.data;
    if (meds == null) {
      return const [
        Padding(
          padding: EdgeInsets.only(top: 60),
          child: Center(child: CircularProgressIndicator()),
        ),
      ];
    }
    final local = _local;
    return [
      if (_own && meds.any((m) => m.enabled)) _ReminderNotices(isArabic: ar),
      if (local != null && meds.any((m) => m.enabled))
        StreamBuilder<Map<String, DateTime>>(
          stream: _takenOn(local),
          builder: (context, s) {
            // Until the records are in, "missed" could be wrong: wait.
            if (!s.hasData) return const SizedBox.shrink();
            final doses = todayDoses(meds, s.data!, local);
            if (doses.isEmpty) return const SizedBox.shrink();
            return Padding(
              padding: const EdgeInsets.only(bottom: MunjiSpace.lg),
              child: _Today(
                doses: doses,
                isArabic: ar,
                zone: local.location,
                taking: _taking,
                onTake: _markTaken,
              ),
            );
          },
        ),
      if (meds.isEmpty)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 40),
          child: Column(
            children: [
              const Icon(Icons.medication_outlined, size: 56, color: MunjiColors.muted),
              const SizedBox(height: MunjiSpace.md),
              Text(ar ? 'لا توجد أدوية بعد' : 'No medicines yet', style: MunjiText.h3),
            ],
          ),
        ),
      for (final m in meds) ...[
        _MedCard(
          alarm: m,
          isArabic: ar,
          onTap: () => _open(m),
          onToggle: (v) => _toggle(m, v),
        ),
        const SizedBox(height: MunjiSpace.md),
      ],
      const SizedBox(height: MunjiSpace.xs),
      ElevatedButton.icon(
        onPressed: _open,
        icon: const Icon(Icons.add_rounded),
        label: Text(ar ? 'إضافة دواء' : 'Add a medicine'),
      ),
    ];
  }
}

/// Why a reminder may be late or missing on this phone, with the way out.
/// "اليوم" / "Today": the day's doses in order, each upcoming, due, taken
/// or missed, with "أخذته" / "Taken" while it may still be marked.
class _Today extends StatelessWidget {
  const _Today({
    required this.doses,
    required this.isArabic,
    required this.zone,
    required this.taking,
    required this.onTake,
  });

  final List<TodayDose> doses;
  final bool isArabic;
  final tz.Location zone;
  final Set<String> taking;
  final ValueChanged<TodayDose> onTake;

  (String, Color) _state(TodayDose d) {
    final ar = isArabic;
    switch (d.state) {
      case DoseState.upcoming:
        return (ar ? 'قادمة' : 'Upcoming', MunjiColors.slate);
      case DoseState.due:
        return (ar ? 'حان موعدها' : 'Due now', MunjiColors.blue);
      case DoseState.taken:
        final t = tz.TZDateTime.from(d.takenAt!, zone);
        final at = medTimeText(t.hour, t.minute, ar);
        return (ar ? 'انأخذت $at' : 'Taken at $at', MunjiColors.ok700);
      case DoseState.missed:
        return (ar ? 'فاتت' : 'Missed', MunjiColors.red);
    }
  }

  @override
  Widget build(BuildContext context) {
    final ar = isArabic;
    return MunjiCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(ar ? 'اليوم' : 'Today', style: MunjiText.h3),
          for (final d in doses) ...[
            const SizedBox(height: MunjiSpace.md),
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '${medTimeText(d.at.hour, d.at.minute, ar)} · ${d.alarm.medName}',
                        style: MunjiText.body.copyWith(color: MunjiColors.ink),
                      ),
                      const SizedBox(height: 2),
                      Text(_state(d).$1,
                          style: MunjiText.body
                              .copyWith(fontSize: 14, color: _state(d).$2)),
                    ],
                  ),
                ),
                if (d.canTake) ...[
                  const SizedBox(width: MunjiSpace.sm),
                  OutlinedButton(
                    onPressed: taking.contains(d.id) ? null : () => onTake(d),
                    child: Text(ar ? 'أخذته' : 'Taken'),
                  ),
                ],
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _ReminderNotices extends StatelessWidget {
  const _ReminderNotices({required this.isArabic});
  final bool isArabic;

  @override
  Widget build(BuildContext context) {
    final ar = isArabic;
    final reminders = MedReminders.instance;
    return ValueListenableBuilder<MedReminderStatus>(
      valueListenable: reminders.status,
      builder: (context, s, _) => Column(
        children: [
          if (!s.notificationsOn)
            MedNotice(
              ar
                  ? 'إشعارات منجي مغلقة، ولن يصلك تذكير بأدويتك.'
                  : 'Munji\'s notifications are off, so you will not be reminded.',
              action: ar ? 'تشغيل الإشعارات' : 'Turn on notifications',
              onAction: () => reminders.askNotifications(orOpenSettings: true),
            )
          else if (!s.exact)
            MedNotice(
              ar ? 'قد يتأخر التذكير قليلًا عن وقته.' : 'Reminders may come a little late.',
              action: ar ? 'التذكير في وقته بالضبط' : 'Remind me right on time',
              onAction: reminders.askExact,
            ),
          if (s.notScheduled.isNotEmpty)
            MedNotice(ar
                ? 'بعض تذكيرات هذه الأدوية لم تُجدول على هذا الجوال: ${s.notScheduled.join('، ')}. افتح التطبيق كل يوم حتى تُجدول.'
                : 'Some reminders for these medicines are not scheduled on this phone: ${s.notScheduled.join(', ')}. Open the app every day so they are.'),
        ],
      ),
    );
  }
}

/// Amber, never red: red is kept for critical findings (munji_theme.dart).
class MedNotice extends StatelessWidget {
  const MedNotice(this.text, {super.key, this.action, this.onAction});
  final String text;
  final String? action;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: MunjiSpace.md),
      child: MunjiCard(
        color: MunjiColors.warn50,
        borderColor: MunjiColors.warn200,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(text, style: MunjiText.body.copyWith(color: MunjiColors.warn700)),
            if (action != null) ...[
              const SizedBox(height: MunjiSpace.sm),
              OutlinedButton(
                onPressed: onAction,
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size(48, 48),
                  foregroundColor: MunjiColors.warn700,
                  side: const BorderSide(color: MunjiColors.warn700),
                ),
                child: Text(action!,
                    style: MunjiText.body.copyWith(color: MunjiColors.warn700)),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _MedCard extends StatelessWidget {
  const _MedCard({
    required this.alarm,
    required this.isArabic,
    required this.onTap,
    required this.onToggle,
  });

  final MedAlarm alarm;
  final bool isArabic;
  final VoidCallback onTap;
  final ValueChanged<bool> onToggle;

  @override
  Widget build(BuildContext context) {
    final ar = isArabic;
    final on = alarm.enabled;
    final strong = on ? MunjiColors.ink : MunjiColors.muted;
    return MunjiCard(
      onTap: onTap,
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(_alarmTime(alarm, ar),
                    style: MunjiText.h2.copyWith(
                        color: on ? MunjiColors.blue : MunjiColors.muted)),
                const SizedBox(height: 4),
                Text(alarm.medName, style: MunjiText.h3.copyWith(color: strong)),
                if (alarm.dose.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(alarm.dose, style: MunjiText.body.copyWith(color: strong)),
                ],
                const SizedBox(height: 4),
                Text(
                  on
                      ? medDaysText(alarm.repeatDays, ar)
                      : (ar ? 'التذكير متوقف' : 'Reminder off'),
                  style: MunjiText.body.copyWith(fontSize: 14, color: MunjiColors.slate),
                ),
              ],
            ),
          ),
          const SizedBox(width: MunjiSpace.sm),
          SizedBox(
            width: 64,
            height: 48,
            child: Semantics(
              label: ar ? 'تذكير ${alarm.medName}' : '${alarm.medName} reminder',
              child: Switch(value: on, onChanged: onToggle),
            ),
          ),
        ],
      ),
    );
  }
}

class _MedDialog extends StatelessWidget {
  const _MedDialog({
    required this.title,
    required this.body,
    required this.no,
    required this.yes,
  });

  final String title, body, no, yes;

  @override
  Widget build(BuildContext context) {
    final style = TextButton.styleFrom(
        minimumSize: const Size(64, 48), foregroundColor: MunjiColors.blue);
    return AlertDialog(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(MunjiRadius.r3)),
      title: Text(title, style: MunjiText.h3),
      content: Text(body, style: MunjiText.body),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          style: style,
          child: Text(no, style: MunjiText.body.copyWith(color: MunjiColors.slate)),
        ),
        TextButton(
          onPressed: () => Navigator.pop(context, true),
          style: style,
          child: Text(yes, style: MunjiText.body.copyWith(color: MunjiColors.blue)),
        ),
      ],
    );
  }
}

// ── add and edit ───────────────────────────────────────────────────────────

/// Pops with true when a medicine was added.
class MedFormScreen extends StatefulWidget {
  const MedFormScreen({
    super.key,
    required this.isArabic,
    required this.repository,
    required this.patientId,
    required this.uid,
    required this.role,
    this.alarm,
  });

  final bool isArabic;
  final MedAlarmRepository repository;
  final String patientId;
  final String uid;
  final String role;

  /// Null to add.
  final MedAlarm? alarm;

  @override
  State<MedFormScreen> createState() => _MedFormScreenState();
}

class _MedFormScreenState extends State<MedFormScreen> {
  late final _name = TextEditingController(text: widget.alarm?.medName);
  late final _dose = TextEditingController(text: widget.alarm?.dose);
  late TimeOfDay _time = switch (widget.alarm?.time) {
    (:final hour, :final minute) => TimeOfDay(hour: hour, minute: minute),
    null => const TimeOfDay(hour: 8, minute: 0),
  };
  late final Set<int> _days = {...widget.alarm?.repeatDays ?? MedAlarm.allDays};
  bool _busy = false;
  String? _error;

  bool get ar => widget.isArabic;
  bool get _adding => widget.alarm == null;

  @override
  void dispose() {
    _name.dispose();
    _dose.dispose();
    super.dispose();
  }

  Future<void> _pickTime() async {
    final t = await showTimePicker(context: context, initialTime: _time);
    if (t != null && mounted) setState(() => _time = t);
  }

  String? _problem() {
    final name = _name.text.trim();
    if (name.isEmpty) return ar ? 'اكتب اسم الدواء.' : 'Enter the medicine\'s name.';
    final key = medKey(name);
    if (key.isEmpty) {
      return ar
          ? 'اكتب اسم الدواء بحروف عربية أو إنجليزية.'
          : 'Write the name in Arabic or English letters.';
    }
    if (!_adding && key != widget.alarm!.medKey) {
      return ar
          ? 'هذا اسم دواء مختلف. احذف هذا الدواء ثم أضف الجديد.'
          : 'That is a different medicine. Delete this one, then add the new one.';
    }
    if (_days.isEmpty) return ar ? 'اختر يومًا واحدًا على الأقل.' : 'Choose at least one day.';
    return null;
  }

  Future<void> _save() async {
    final problem = _problem();
    setState(() => _error = problem);
    if (problem != null) return;

    final draft = MedDraft(
      medName: _name.text.trim(),
      dose: _dose.text.trim(),
      timeLocal: '${_time.hour.toString().padLeft(2, '0')}:'
          '${_time.minute.toString().padLeft(2, '0')}',
      repeatDays: _days.toList()..sort(),
    );
    setState(() => _busy = true);
    try {
      if (_adding) {
        final result = await widget.repository.add(
          patientId: widget.patientId,
          uid: widget.uid,
          role: widget.role,
          draft: draft,
        );
        if (!mounted) return;
        switch (result) {
          case MedAdded():
            Navigator.of(context).pop(true);
          case MedDuplicate(:final alarm):
            setState(() => _busy = false);
            await _offerExisting(alarm);
        }
      } else {
        await _settle(widget.repository.edit(widget.alarm!, uid: widget.uid, draft: draft));
        if (mounted) Navigator.of(context).pop(false);
      }
    } catch (e) {
      if (mounted) setState(() => _error = authErrorMessage(e, ar));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Offline, Firestore applies the change here at once and answers only
  /// when it reaches the server; the form must not wait for that.
  Future<void> _settle(Future<void> write) =>
      write.timeout(_serverWait, onTimeout: () {});

  /// A choice, not an error: they were trying to help.
  Future<void> _offerExisting(MedAlarm existing) async {
    final open = await showDialog<bool>(
      context: context,
      builder: (ctx) => _MedDialog(
        title: ar ? 'هذا الدواء مضاف من قبل' : 'Already on the list',
        body: ar
            ? '${existing.medName}، الساعة ${_alarmTime(existing, ar)}.'
            : '${existing.medName}, at ${_alarmTime(existing, ar)}.',
        no: ar ? 'رجوع' : 'Back',
        yes: ar ? 'افتح الموجود' : 'Open it',
      ),
    );
    if (open != true || !mounted) return;
    Navigator.of(context).pushReplacement(screenRoute<bool>(
      context,
      (_) => MedFormScreen(
        isArabic: ar,
        repository: widget.repository,
        patientId: widget.patientId,
        uid: widget.uid,
        role: widget.role,
        alarm: existing,
      ),
    ));
  }

  Future<void> _delete() async {
    final alarm = widget.alarm!;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => _MedDialog(
        title: ar ? 'حذف ${alarm.medName}؟' : 'Delete ${alarm.medName}?',
        body: ar ? 'سيتوقف التذكير بهذا الدواء.' : 'Its reminders will stop.',
        no: ar ? 'إلغاء' : 'Cancel',
        yes: ar ? 'حذف' : 'Delete',
      ),
    );
    if (ok != true || !mounted) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await _settle(widget.repository.delete(alarm));
      if (mounted) Navigator.of(context).pop(false);
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = authErrorMessage(e, ar);
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final names = ar ? _daysAr : _daysEn;
    return Scaffold(
      backgroundColor: MunjiColors.bg,
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(
              MunjiSpace.lg, MunjiSpace.xs, MunjiSpace.lg, MunjiSpace.xxl),
          children: [
            Row(
              children: [
                IconButton(
                  onPressed: () => Navigator.of(context).maybePop(),
                  icon: const BackButtonIcon(),
                  color: MunjiColors.ink,
                ),
                Expanded(
                  child: Text(
                    _adding
                        ? (ar ? 'إضافة دواء' : 'Add a medicine')
                        : (ar ? 'تعديل الدواء' : 'Edit medicine'),
                    style: MunjiText.h2,
                  ),
                ),
              ],
            ),
            const SizedBox(height: MunjiSpace.lg),
            MunjiField(
              label: ar ? 'اسم الدواء' : 'Medicine name',
              controller: _name,
              hint: ar ? 'مثال: Aspirin 100 mg' : 'e.g. Aspirin 100 mg',
              inputFormatters: [LengthLimitingTextInputFormatter(80)],
              enabled: !_busy,
            ),
            const SizedBox(height: MunjiSpace.lg),
            MunjiField(
              label: ar ? 'الجرعة (اختياري)' : 'Dose (optional)',
              controller: _dose,
              hint: ar ? 'مثال: حبة واحدة' : 'e.g. 1 tablet',
              inputFormatters: [LengthLimitingTextInputFormatter(60)],
              enabled: !_busy,
            ),
            const SizedBox(height: MunjiSpace.lg),
            Text(ar ? 'الوقت' : 'Time', style: MunjiText.label),
            const SizedBox(height: 6),
            MunjiCard(
              onTap: _busy ? null : _pickTime,
              child: Row(
                children: [
                  const Icon(Icons.schedule_rounded, color: MunjiColors.blue, size: 26),
                  const SizedBox(width: MunjiSpace.md),
                  Expanded(
                    child: Text(medTimeText(_time.hour, _time.minute, ar),
                        style: MunjiText.h2),
                  ),
                  Text(ar ? 'تغيير' : 'Change',
                      style: MunjiText.body.copyWith(color: MunjiColors.blue)),
                ],
              ),
            ),
            const SizedBox(height: MunjiSpace.lg),
            Text(ar ? 'الأيام' : 'Days', style: MunjiText.label),
            const SizedBox(height: 6),
            Wrap(
              spacing: MunjiSpace.sm,
              runSpacing: MunjiSpace.sm,
              children: [
                _DayButton(
                  label: ar ? 'كل الأيام' : 'Every day',
                  selected: _days.length == 7,
                  onTap: _busy
                      ? null
                      : () => setState(() => _days.length == 7
                          ? _days.clear()
                          : _days.addAll(MedAlarm.allDays)),
                ),
                for (final d in MedAlarm.allDays)
                  _DayButton(
                    label: names[d],
                    selected: _days.contains(d),
                    onTap: _busy
                        ? null
                        : () => setState(
                            () => _days.contains(d) ? _days.remove(d) : _days.add(d)),
                  ),
              ],
            ),
            const SizedBox(height: MunjiSpace.xl),
            if (_error != null) MedNotice(_error!),
            ElevatedButton(
              onPressed: _busy ? null : _save,
              child: _busy
                  ? const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2.2, color: Colors.white))
                  : Text(ar ? 'حفظ' : 'Save'),
            ),
            if (!_adding) ...[
              const SizedBox(height: MunjiSpace.md),
              OutlinedButton.icon(
                onPressed: _busy ? null : _delete,
                icon: const Icon(Icons.delete_outline_rounded),
                label: Text(ar ? 'حذف الدواء' : 'Delete medicine',
                    style: MunjiText.body.copyWith(color: MunjiColors.slate)),
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size.fromHeight(50),
                  foregroundColor: MunjiColors.slate,
                  side: const BorderSide(color: MunjiColors.line),
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(MunjiRadius.r2)),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _DayButton extends StatelessWidget {
  const _DayButton({required this.label, required this.selected, required this.onTap});
  final String label;
  final bool selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      selected: selected,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(MunjiRadius.r2),
        child: Container(
          constraints: const BoxConstraints(minWidth: 72, minHeight: 48),
          padding: const EdgeInsets.symmetric(horizontal: MunjiSpace.md, vertical: 12),
          decoration: BoxDecoration(
            color: selected ? MunjiColors.blue : MunjiColors.surface,
            borderRadius: BorderRadius.circular(MunjiRadius.r2),
            border: Border.all(color: selected ? MunjiColors.blue : MunjiColors.line),
          ),
          child: Text(
            label,
            textAlign: TextAlign.center,
            style: MunjiText.body
                .copyWith(color: selected ? Colors.white : MunjiColors.ink),
          ),
        ),
      ),
    );
  }
}
