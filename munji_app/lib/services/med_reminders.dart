import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_timezone/flutter_timezone.dart';
import 'package:timezone/data/latest_all.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;

import 'local_notifications.dart';
import 'med_alarms.dart';
import 'med_doses.dart' show medPayload, medTakenAction;
import 'med_schedule.dart';

/// What the medicines screen tells the patient about their reminders.
class MedReminderStatus {
  const MedReminderStatus({
    this.notificationsOn = true,
    this.exact = true,
    this.notScheduled = const {},
  });

  final bool notificationsOn;

  /// False when Android may deliver a few minutes late.
  final bool exact;

  /// Medicines with at least one reminder the phone does not hold.
  final Set<String> notScheduled;
}

/// The phone's side of the reminders. Separate so the logic in
/// [MedReminders] is tested without a phone.
abstract class MedNotifier {
  /// Pending limit of the platform, or null.
  int? get limit;

  /// Prepares the plugin and returns the phone's time zone name.
  Future<String> prepare();
  Future<bool> notificationsOn();
  Future<bool> canBeExact();
  Future<bool> askNotifications();
  Future<void> askExact();
  Future<void> openSettings();
  Future<Set<int>> pendingIds();
  Future<Set<int>> shownIds();
  Future<void> cancel(int id);
  Future<void> schedule(MedReminder r, {required bool isArabic, required bool exact});
}

/// Medicine reminders on the patient's own phone: local notifications, no
/// server push.
///
/// While a patient is signed in this listens to their `medAlarms`, so a
/// medicine the caregiver adds is scheduled here too. Known limit: only
/// while the app is running. If it is fully closed, the next opening picks
/// the change up. What is already scheduled fires without the app.
class MedReminders with WidgetsBindingObserver {
  MedReminders({MedNotifier? notifier, MedAlarmRepository Function()? repository})
      : _notifier = notifier ?? PluginMedNotifier(),
        _repository = repository ?? MedAlarmRepository.new;

  static final MedReminders instance = MedReminders();

  final MedNotifier _notifier;
  final MedAlarmRepository Function() _repository;

  final ValueNotifier<MedReminderStatus> status =
      ValueNotifier(const MedReminderStatus());

  String? _uid;
  bool _isArabic = true;
  bool _observing = false;
  bool _cleared = false;
  StreamSubscription<Object?>? _sub;
  Timer? _retry;
  List<MedAlarm>? _alarms;
  String? _done; // what the last complete sync scheduled

  // One job at a time, so a sign-out never interleaves with a sync.
  Future<void> _queue = Future.value();

  Future<void> _enqueue(Future<void> Function() job) =>
      _queue = _queue.then((_) => job()).catchError((Object e) {
        debugPrint('[meds] $e');
      });

  /// For a signed-in patient. Safe to call on every rebuild.
  void start(String uid, {required bool isArabic}) {
    final sameLanguage = _isArabic == isArabic;
    _isArabic = isArabic;
    if (_uid == uid) {
      if (!sameLanguage) refresh();
      return;
    }
    _uid = uid;
    _cleared = false;
    _alarms = null;
    _done = null;
    if (!_observing) {
      _observing = true;
      WidgetsBinding.instance.addObserver(this);
    }
    _listen(uid);
  }

  void _listen(String uid) {
    _retry?.cancel();
    _sub?.cancel();
    _sub = _repository().watchWithSource(uid).listen((s) {
      // A cold cache answers "nothing" before the server does. Acting on it
      // would drop reminders that are still wanted.
      if (_alarms == null && s.alarms.isEmpty && s.fromCache) return;
      _alarms = s.alarms;
      refresh();
    }, onError: (Object e) {
      // Keep what is scheduled: a failed read is not "no medicines".
      debugPrint('[meds] listen failed: $e');
      _retry = Timer(const Duration(seconds: 30), () {
        if (_uid == uid) _listen(uid);
      });
    });
  }

  /// Signed out, deleted, or not a patient: no reminder may stay on this
  /// phone. Also cancels what an earlier run of the app scheduled.
  Future<void> stop() {
    _uid = null;
    _alarms = null;
    _done = null;
    _sub?.cancel();
    _sub = null;
    _retry?.cancel();
    if (_observing) {
      _observing = false;
      WidgetsBinding.instance.removeObserver(this);
    }
    if (_cleared) return _queue;
    _cleared = true;
    return _enqueue(() async {
      try {
        await _notifier.prepare();
        final ids = {...await _notifier.pendingIds(), ...await _notifier.shownIds()};
        for (final id in ids.where(isMedReminderId)) {
          await _notifier.cancel(id);
        }
        _done = null; // a sync cut short by this may have set it
        status.value = const MedReminderStatus();
      } catch (_) {
        _cleared = false; // the next call tries again
        rethrow;
      }
    });
  }

  /// Back in the app: the time zone or a permission may have changed.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) refresh();
  }

  /// Makes the phone hold exactly the reminders the medicines ask for.
  Future<void> refresh() {
    final uid = _uid;
    if (uid == null) return _queue;
    return _enqueue(() => _sync(uid));
  }

  Future<void> _sync(String uid) async {
    final alarms = _alarms;
    if (_uid != uid || alarms == null) return;

    final zone = await _notifier.prepare();
    final on = await _notifier.notificationsOn();
    final exact = await _notifier.canBeExact();

    final all = planReminders(alarms);
    final limit = _notifier.limit;
    final (:kept, :dropped) = limit == null
        ? (kept: all, dropped: const <MedReminder>[])
        : soonest(all, DateTime.now(), limit);
    final missing = {for (final r in dropped) r.medName};

    final key = '$zone|$exact|$_isArabic|${([...kept]..sort((a, b) => a.id - b.id)).join('\n')}';
    if (key != _done) {
      final wanted = {for (final r in kept) r.id};
      // Everything is scheduled again below, which replaces by id. Only the
      // ids no longer wanted are cancelled: cancelling one that stays would
      // also wipe the reminder the patient has just received.
      for (final id in await _notifier.pendingIds()) {
        if (_uid != uid) return;
        if (isMedReminderId(id) && !wanted.contains(id)) await _notifier.cancel(id);
      }
      var failed = false;
      for (final r in kept) {
        if (_uid != uid) return; // signed out; stop() is next in the queue
        try {
          await _notifier.schedule(r, isArabic: _isArabic, exact: exact);
        } catch (e) {
          debugPrint('[meds] schedule failed: $e');
          failed = true;
          missing.add(r.medName);
        }
      }
      _done = failed ? null : key;
    }
    if (_uid != uid) return;
    status.value =
        MedReminderStatus(notificationsOn: on, exact: exact, notScheduled: missing);
  }

  /// Asks to show notifications if they are off, and returns whether they
  /// are on. With [orOpenSettings], a system that no longer asks (the
  /// patient refused before) gets its settings page opened instead.
  Future<bool> askNotifications({bool orOpenSettings = false}) async {
    var on = false;
    try {
      await _notifier.prepare();
      on = await _notifier.notificationsOn();
      if (!on) {
        final clock = Stopwatch()..start();
        on = await _notifier.askNotifications();
        // An answer this fast is the system's, not the patient's.
        if (!on && orOpenSettings && clock.elapsedMilliseconds < 500) {
          await _notifier.openSettings();
        }
      }
    } catch (e) {
      debugPrint('[meds] permission: $e');
    }
    await refresh();
    return on;
  }

  Future<bool> canBeExact() async {
    try {
      await _notifier.prepare();
      return await _notifier.canBeExact();
    } catch (e) {
      debugPrint('[meds] exact: $e');
      return true;
    }
  }

  /// Opens the system page for exact alarms.
  Future<void> askExact() async {
    try {
      await _notifier.askExact();
    } catch (e) {
      debugPrint('[meds] exact: $e');
    }
    await refresh();
  }
}

/// [MedNotifier] on `flutter_local_notifications`. Does nothing off Android
/// and iOS.
class PluginMedNotifier implements MedNotifier {
  final _plugin = LocalNotifications.plugin;
  bool _ready = false;

  static bool get _isAndroid =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
  static bool get _isIos => !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;
  static bool get _supported => _isAndroid || _isIos;

  AndroidFlutterLocalNotificationsPlugin? get _android =>
      _plugin.resolvePlatformSpecificImplementation<
          AndroidFlutterLocalNotificationsPlugin>();
  IOSFlutterLocalNotificationsPlugin? get _ios =>
      _plugin.resolvePlatformSpecificImplementation<
          IOSFlutterLocalNotificationsPlugin>();

  @override
  int? get limit => _isIos ? iosPendingLimit : null;

  @override
  Future<String> prepare() async {
    if (!_supported) return '';
    if (!_ready) {
      tzdata.initializeTimeZones();
      await LocalNotifications.prepare();
      _ready = true;
    }
    final name = (await FlutterTimezone.getLocalTimezone()).identifier;
    try {
      tz.setLocalLocation(tz.getLocation(name));
    } on tz.LocationNotFoundException {
      // e.g. "GMT+03:00", a phone set to a bare offset
      final zone = tz.TimeZone(DateTime.now().timeZoneOffset,
          isDst: false, abbreviation: name);
      tz.setLocalLocation(tz.Location(name, [tz.minTime], [0], [zone]));
    }
    return name;
  }

  @override
  Future<bool> notificationsOn() async {
    if (_isAndroid) return await _android?.areNotificationsEnabled() ?? true;
    if (_isIos) return (await _ios?.checkPermissions())?.isEnabled ?? false;
    return true;
  }

  // True below Android 12 and on iOS, where there is nothing to ask.
  @override
  Future<bool> canBeExact() async =>
      !_isAndroid || (await _android?.canScheduleExactNotifications() ?? true);

  @override
  Future<bool> askNotifications() async {
    if (_isAndroid) return await _android?.requestNotificationsPermission() ?? true;
    if (_isIos) {
      return await _ios?.requestPermissions(alert: true, sound: true) ?? false;
    }
    return true;
  }

  @override
  Future<void> askExact() async {
    if (_isAndroid) await _android?.requestExactAlarmsPermission();
  }

  @override
  Future<void> openSettings() async {
    if (_isAndroid) await _android?.openAppNotificationSettings();
    if (_isIos) await _ios?.openAppNotificationSettings();
  }

  @override
  Future<Set<int>> pendingIds() async => !_supported
      ? {}
      : {for (final p in await _plugin.pendingNotificationRequests()) p.id};

  @override
  Future<Set<int>> shownIds() async => !_supported
      ? {}
      : {
          for (final n in await _plugin.getActiveNotifications())
            if (n.id != null) n.id!,
        };

  @override
  Future<void> cancel(int id) => _plugin.cancel(id: id);

  @override
  Future<void> schedule(MedReminder r,
      {required bool isArabic, required bool exact}) async {
    if (!_supported) return;
    final text = reminderText(r, isArabic: isArabic);
    final t = r.nextAfter(DateTime.now());
    await _plugin.zonedSchedule(
      id: r.id,
      title: isArabic ? 'تذكير الأدوية' : 'Medicine reminder',
      body: text,
      scheduledDate:
          tz.TZDateTime(tz.local, t.year, t.month, t.day, t.hour, t.minute),
      notificationDetails: NotificationDetails(
        android: AndroidNotificationDetails(
          'munji_medicines',
          isArabic ? 'تذكير الأدوية' : 'Medicine reminders',
          importance: Importance.high,
          priority: Priority.high,
          category: AndroidNotificationCategory.reminder,
          styleInformation: BigTextStyleInformation(text),
          // opens the app, which records the dose and says so
          actions: [
            AndroidNotificationAction(
              medTakenAction,
              isArabic ? 'أخذته' : 'Taken',
              showsUserInterface: true,
            ),
          ],
        ),
        iOS: DarwinNotificationDetails(
            presentBanner: true,
            presentList: true,
            presentSound: true,
            categoryIdentifier: LocalNotifications.medCategory(isArabic)),
      ),
      // Pressed, it opens the medicines; "Taken" records the dose too.
      payload: r.medKey.isEmpty
          ? null
          : medPayload(
              patientId: r.patientId,
              medKey: r.medKey,
              hour: r.hour,
              minute: r.minute),
      androidScheduleMode: exact
          ? AndroidScheduleMode.exactAllowWhileIdle
          : AndroidScheduleMode.inexactAllowWhileIdle,
      matchDateTimeComponents: r.weekday == null
          ? DateTimeComponents.time
          : DateTimeComponents.dayOfWeekAndTime,
    );
  }
}

String reminderText(MedReminder r, {required bool isArabic}) =>
    '${isArabic ? 'وقت دواء' : 'Time for'} ${r.medName} ${r.dose}'.trim();
