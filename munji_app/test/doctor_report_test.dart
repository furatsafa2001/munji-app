// Task D1: the AI's rhythm analysis in the doctor's report.
//
// The fixture is the task's: the week 20 to 26 December 2026 (Riyadh), wear
// A (final, 24 h), wear B (periodic, 2 h, in progress), wear C (outside the
// period), wear D (a json that does not parse), and the example strips of A
// (two PVC, one couplet, one NSVT). D7 draws the strips from the V1 strip
// fixture (strip_v2_fixture.ecg).
//
// Each test's expected result was written in its comment before its first
// run; the result is under it.
import 'dart:convert';
import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/screens/caregiver_screens.dart';
import 'package:munji_app/screens/history_screen.dart';
import 'package:munji_app/screens/reports_screen.dart';
import 'package:munji_app/services/ai_report_data.dart';
import 'package:munji_app/services/ecg_capture.dart';
import 'package:munji_app/services/history_data.dart';
import 'package:munji_app/services/report_data.dart';
import 'package:munji_app/services/report_pdf.dart';

import 'support/w1_fakes.dart';

const _pid = 'p1';
const _sessionA = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const _sessionB = 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
const _sessionC = 'cccccccccccccccccccccccccccccccc';
const _sessionD = 'dddddddddddddddddddddddddddddddd';

/// Riyadh wall time [h]:[m] on [day] December 2026, as an instant.
DateTime _riyadh(int day, int h, [int m = 0]) => DateTime.utc(2026, 12, day, h, m).subtract(Riyadh.offset);

final _week = ReportPeriod(DateTime.utc(2026, 12, 20), DateTime.utc(2026, 12, 26));

Map<String, Object?> _reportA() => {
      'rhythm_windows': 400,
      'af_windows': 40,
      'af_minutes': 10.0,
      'beats': {'N': 9000, 'PAC': 100, 'PVC': 900},
      'pac_count': 100,
      'couplets': 3,
      'triplets': 1,
      'nsvt': 2,
      'nsvt_runs': [
        [100.0, 102.0, 5, 150.0],
        [5000.0, 5003.0, 8, 160.0],
      ],
      'long_vt_runs': <Object?>[],
      'bigeminy_episodes': 1,
      'trigeminy_episodes': 0,
      'pvc_burden': {
        'daily': {
          '0': {'beats': 10000, 'pvc': 900, 'burden': 0.09, 'tier': 'info'},
        },
        'peak_hour': {'t': 3600, 'burden': 0.20, 'beats': 600, 'tier': 'critical'},
      },
      'analysis_hours': {
        'rate': {'monitored': 24, 'analysed': 22},
      },
      'alerts': [
        [43200.0, 'pause', 'warning'],
      ],
      'small_signal': false,
      'baseline_wide': false,
    };

Map<String, Object?> _reportB() => {
      'rhythm_windows': 200,
      'af_windows': 0,
      'af_minutes': 0.0,
      'beats': {'N': 4500, 'PAC': 50, 'PVC': 500},
      'pac_count': 50,
      'couplets': 0,
      'triplets': 0,
      'nsvt': 0,
      'nsvt_runs': <Object?>[],
      'long_vt_runs': <Object?>[],
      'bigeminy_episodes': 0,
      'trigeminy_episodes': 2,
      'pvc_burden': {
        'daily': {
          '0': {'beats': 5050, 'pvc': 500, 'burden': 0.0990099, 'tier': 'info'},
        },
        'peak_hour': null,
      },
      'analysis_hours': {
        'rate': {'monitored': 2, 'analysed': 2},
      },
      'alerts': <Object?>[],
      'small_signal': true,
      'baseline_wide': false,
    };

/// A wear with no beats, no rhythm windows and every count 0 (D4).
Map<String, Object?> _reportZero() => {
      'rhythm_windows': 0,
      'af_windows': 0,
      'af_minutes': 0.0,
      'beats': {'N': 0, 'PAC': 0, 'PVC': 0},
      'pac_count': 0,
      'couplets': 0,
      'triplets': 0,
      'nsvt': 0,
      'nsvt_runs': <Object?>[],
      'long_vt_runs': <Object?>[],
      'bigeminy_episodes': 0,
      'trigeminy_episodes': 0,
      'pvc_burden': {'daily': <String, Object?>{}, 'peak_hour': null},
      'analysis_hours': {
        'rate': {'monitored': 1, 'analysed': 0},
      },
      'alerts': <Object?>[],
      'small_signal': false,
      'baseline_wide': false,
    };

AiWear _wear(String id, String kind, DateTime start, double atSec, Map<String, Object?> report) =>
    AiWear(sessionId: id, startedAt: start, atSec: atSec, kind: kind, report: report);

AiWear get _a => _wear(_sessionA, 'final', _riyadh(20, 8), 86400, _reportA());
AiWear get _b => _wear(_sessionB, 'periodic', _riyadh(22, 8), 7200, _reportB());

Recording _strip(String id, String kind, DateTime start) => Recording(
      id: id,
      startedAt: start,
      durationSec: 10,
      storagePath: 'patients/$_pid/recordings/$id.ecg',
      avgHr: null,
      saved: false,
      kind: 'example',
      deviceSerial: null,
      sessionId: _sessionA,
      exampleKind: kind,
    );

/// A's strips: two PVC (09:00 and 08:30), a couplet and an NSVT.
List<Recording> get _strips => [
      _strip('pvc0900', 'PVC', _riyadh(20, 9)),
      _strip('pvc0830', 'PVC', _riyadh(20, 8, 30)),
      _strip('couplet1', 'couplet', _riyadh(20, 10)),
      _strip('nsvt1', 'NSVT', _riyadh(20, 11)),
    ];

AiPeriodReport get _fixture => AiPeriodReport.of([_a, _b], unreadable: 1, strips: _strips);

/// The fixture in a fake Firestore: A, B, C and D, A's strips, and two
/// recordings that are not example strips. [shift] moves every time (D6's
/// caregiver part, whose period is the week ending today).
Future<FakeFirebaseFirestore> _db({Duration shift = Duration.zero}) async {
  final db = FakeFirebaseFirestore();
  Future<void> wear(String id, String kind, DateTime start, double atSec, String json) =>
      db.doc('users/$_pid/aiReports/$id').set({
        'sessionId': id,
        'kind': kind,
        'atSec': atSec,
        'startedAt': Timestamp.fromDate(start.add(shift)),
        'modelVersion': 'test',
        'schemaVersion': 1,
        'json': json,
        'sizeBytes': utf8.encode(json).length,
      });
  await wear(_sessionA, 'final', _riyadh(20, 8), 86400, jsonEncode(_reportA()));
  await wear(_sessionB, 'periodic', _riyadh(22, 8), 7200, jsonEncode(_reportB()));
  await wear(_sessionC, 'final', _riyadh(1, 8), 86400, jsonEncode(_reportA()));
  await wear(_sessionD, 'final', _riyadh(21, 8), 3600, '{"beats": not json');
  for (final s in _strips) {
    await db.doc('users/$_pid/recordings/${s.id}').set({
      'kind': 'example',
      'sessionId': _sessionA,
      'exampleKind': s.exampleKind,
      'startedAt': Timestamp.fromDate(s.startedAt.add(shift)),
      'durationSec': 10,
      'storagePath': s.storagePath,
      'saved': false,
      'complete': true,
      'missingSamples': 0,
    });
  }
  await addRecording(db, _pid, 'manual1', 'manual', _riyadh(20, 12).add(shift));
  await addRecording(db, _pid, 'event1', 'event', _riyadh(20, 13).add(shift));
  return db;
}

Widget _screen(FakeFirebaseFirestore db, {required bool ar, DateTime? now}) => app(
      ReportsScreen(
        isArabic: ar,
        fullName: 'Test',
        patientId: _pid,
        repository: ReportRepository(db: db),
        aiRepository: AiReportRepository(db: db),
        history: FakeHistory(db),
        now: now ?? _riyadh(26, 12),
      ),
      ar: ar,
    );

/// A tall screen, so the whole list is built.
void _tall(WidgetTester w) {
  w.view.physicalSize = const Size(900, 5000);
  w.view.devicePixelRatio = 1;
  addTearDown(w.view.reset);
}

String? _text(WidgetTester w, Key key) => (w.widget(find.byKey(key)) as Text).data;

const _ar = {
  'title': 'تحليل النظم الآلي',
  'covered': 'الوقت المشمول: من 20 ديسمبر 08:00 إلى 22 ديسمبر 10:00، مستمرة',
  'inProgress': 'لبسة مستمرة، التحليل لين 22 ديسمبر 10:00',
  'unreadable': 'تعذر قراءة لبسة واحدة',
  'hours': 'الساعات المحللة: 24 من 26',
  'alert': '20 ديسمبر 20:00 · توقف قصير في النبض (pause)',
  'small': 'الإشارة صغيرة في جزء من التسجيل، والعدّ قد يكون أقل دقة',
  'note': 'هذا التحليل آلي ولم يراجعه فني تخطيط قلب. للمراقبة فقط، وليس تشخيصًا.',
};

const _en = {
  'title': 'Automated rhythm analysis',
  'covered': 'Time covered: 20 Dec 08:00 to 22 Dec 10:00, in progress',
  'inProgress': 'A wear in progress, analysed up to 22 Dec 10:00',
  'unreadable': 'One wear could not be read',
  'hours': 'Hours analysed: 24 of 26',
  'alert': '20 Dec 20:00 · Short pause in heartbeat (pause)',
  'small': 'The signal was small in part of the recording, so the counts may be less accurate',
  'note': 'Automated analysis, not reviewed by an ECG technician. For monitoring only, not a diagnosis.',
};

/// The rows of the fixture, label to value, in order.
const _rowsAr = {
  'PVC (ضربات بطينية مبكرة)': '1400',
  'PVC burden (نسبة الضربات البطينية)': '9.3%  ≥5%',
  'أعلى يوم': '9.9%  ≥5%',
  'أعلى ساعة': '20.0%  ≥15%',
  'Couplets (ضربتين متتاليتين)': '3',
  'Triplets (ثلاث ضربات متتالية)': '1',
  'NSVT (تسرّع بطيني قصير)': '2 · أطول 8 ضربات · أسرع 160 bpm',
  'Bigeminy (نوبات تناوب ثنائي)': '1',
  'Trigeminy (نوبات تناوب ثلاثي)': '2',
  'PAC (ضربات أذينية مبكرة)': '150',
  'AF/AFL (رجفان أو رفرفة أذينية)': '6.7% · 10 دقيقة',
};

const _rowsEn = {
  'PVC': '1400',
  'PVC burden': '9.3%  ≥5%',
  'Highest day': '9.9%  ≥5%',
  'Peak hour': '20.0%  ≥15%',
  'Couplets': '3',
  'Triplets': '1',
  'NSVT': '2 · longest 8 beats · fastest 160 bpm',
  'Bigeminy episodes': '1',
  'Trigeminy episodes': '2',
  'PAC': '150',
  'AF/AFL': '6.7% · 10 min',
};

void main() {
  setUp(() async => freshDevice());

  test('D1 the add-up functions on A + B', () {
    // Expected (before the first run): 2 wears, earliest first (A, B);
    // covers 20 Dec 08:00 to 22 Dec 10:00 Riyadh, the last wear (B) in
    // progress; in progress: B only; stopped: none; 1 unreadable.
    // Hours analysed 24 of 26. PVC 1400; burden 1400 / 15050, shown 9.3,
    // tier info, mark ≥5%; highest day 9.9 (≥5%); peak hour 20.0 (≥15%).
    // Couplets 3, triplets 1, NSVT 2, longest 8 beats, fastest 160 bpm,
    // sustained VT 0, bigeminy 1, trigeminy 2, PAC 150; nothing unknown.
    // AF/AFL 40 / 600, shown 6.7, 10 minutes. One alert, pause (warning) at
    // 20 Dec 20:00 Riyadh. Small signal yes, wide baseline no.
    // Result: as expected, first run (27 Dec 2026).
    final r = _fixture;
    expect(r.wears.map((w) => w.sessionId), [_sessionA, _sessionB]);
    expect(r.from, _riyadh(20, 8));
    expect(r.to, _riyadh(22, 10));
    expect(r.lastInProgress, isTrue);
    expect(r.inProgress.map((w) => w.sessionId), [_sessionB]);
    expect(r.stopped, isEmpty);
    expect(r.unreadable, 1);
    expect((r.hoursAnalysed.value, r.hoursMonitored.value), (24, 26));
    expect(r.pvc.value, 1400);
    expect(r.burden!.fraction, 1400 / 15050);
    expect((r.burden!.percent, r.burden!.tier, r.burden!.mark), ('9.3', 'info', '≥5%'));
    expect((r.highestDay!.percent, r.highestDay!.mark), ('9.9', '≥5%'));
    expect((r.peakHour!.percent, r.peakHour!.mark), ('20.0', '≥15%'));
    expect([r.couplets.value, r.triplets.value, r.nsvt.value], [3, 1, 2]);
    expect((r.nsvtLongestBeats, r.nsvtFastestBpm), (8, 160.0));
    expect(r.sustainedVt, 0);
    expect([r.bigeminy.value, r.trigeminy.value, r.pac.value], [1, 2, 150]);
    for (final s in [r.pvc, r.couplets, r.triplets, r.nsvt, r.bigeminy, r.trigeminy, r.pac, r.afMinutes]) {
      expect(s.unknown, 0);
    }
    expect((r.burdenUnknown, r.afUnknown), (0, 0));
    expect(r.afBurden, 40 / 600);
    expect(AiPeriodReport.percent(r.afBurden), '6.7');
    expect(r.afMinutes.value, 10);
    expect(r.alerts.length, 1);
    expect((r.alerts.single.at, r.alerts.single.kind, r.alerts.single.severity),
        (_riyadh(20, 20), 'pause', 'warning'));
    expect((r.smallSignal, r.baselineWide), (true, false));
  });

  test('D1b null is not known, never 0', () {
    // Expected (before the first run): with A's couplets, af_minutes and
    // beats.N null, the totals are A + B over the known values: couplets 0
    // with 1 unknown, AF minutes 0 with 1 unknown; the PVC burden leaves A
    // out (500 / 5050 = 9.9) with 1 unknown; the PVC count (A and B both
    // known) is 1400 with none unknown.
    // Result: as expected, first run (27 Dec 2026).
    final a = _reportA()
      ..['couplets'] = null
      ..['af_minutes'] = null
      ..['beats'] = {'N': null, 'PAC': 100, 'PVC': 900};
    final r = AiPeriodReport.of([_wear(_sessionA, 'final', _riyadh(20, 8), 86400, a), _b]);
    expect((r.couplets.value, r.couplets.unknown), (0, 1));
    expect((r.afMinutes.value, r.afMinutes.unknown), (0, 1));
    expect((r.burden!.percent, r.burdenUnknown), ('9.9', 1));
    expect((r.pvc.value, r.pvc.unknown), (1400, 0));
  });

  test('D2 the repository on the fixture in fake_cloud_firestore', () async {
    // Expected (before the first run): A and B kept, C left out (1 Dec,
    // inside the 30-day look-back but not overlapping), D skipped and
    // counted (unreadable 1); the strips are A's four example strips, not
    // the manual recording or the alert strip.
    // Result (first run, 27 Dec 2026): failed on the last check only. B's
    // state is in progress and its end is the same instant, 22 Dec 07:00 UTC,
    // but read back as a local DateTime (Timestamp.toDate), and DateTime ==
    // also compares isUtc. Stopped and reported. The other checks passed.
    // Fixed in the code, with approval (AiWear.fromDoc reads startedAt as
    // UTC); the check is unchanged. Second run (27 Dec 2026): as expected.
    final load = await AiReportRepository(db: await _db()).load(_pid, _week);
    expect(load.wears.map((w) => w.sessionId).toSet(), {_sessionA, _sessionB});
    expect(load.unreadable, 1);
    expect(load.strips.map((s) => s.id).toSet(), {'pvc0900', 'pvc0830', 'couplet1', 'nsvt1'});
    final b = load.wears.firstWhere((w) => w.sessionId == _sessionB);
    expect((b.state, b.end), (WearState.inProgress, _riyadh(22, 10)));
  });

  testWidgets('D3 a period with no wear', (w) async {
    // Expected (before the first run): the pure report is empty; on the
    // screen (the week 1 to 7 November, nothing there), the section shows
    // its title and "ما فيه تحليل في هذي الفترة", its note, and none of its
    // numbers (no covered line, no hours, no row, no strip row); no export
    // button (no summary data and no wear).
    // Result: as expected, first run (27 Dec 2026).
    expect(AiPeriodReport.of(const []).isEmpty, isTrue);
    _tall(w);
    await w.pumpWidget(_screen(await _db(), ar: true, now: DateTime.utc(2026, 11, 7, 9)));
    await settle(w);
    expect(find.text(_ar['title']!), findsOneWidget);
    expect(_text(w, const Key('ai-empty')), 'ما فيه تحليل في هذي الفترة');
    expect(find.byKey(const Key('ai-covered')), findsNothing);
    expect(find.byKey(const Key('ai-hours')), findsNothing);
    expect(find.byWidgetPredicate((x) => x.key is ValueKey<String> &&
        ((x.key as ValueKey<String>).value.startsWith('ai-row-') || (x.key as ValueKey<String>).value.startsWith('strip-'))),
        findsNothing);
    expect(find.text('تصدير تقرير PDF'), findsNothing);
    await endTest(w);
  });

  testWidgets('D4 no beats, no rhythm windows, every count 0', (w) async {
    // Expected (before the first run): AF/AFL burden null, shown "—" (the
    // row "— · 0 دقيقة"), PVC burden null, shown "—", never 0%; every one of
    // the 7 strip rows "لا يوجد".
    // Result: as expected, first run (27 Dec 2026).
    final r = AiPeriodReport.of([_wear(_sessionA, 'final', _riyadh(20, 8), 3600, _reportZero())]);
    expect((r.afBurden, r.burden), (null, null));
    for (final k in exampleKinds) {
      expect(r.stripState(k), StripState.none, reason: k);
    }
    final db = FakeFirebaseFirestore();
    await db.doc('users/$_pid/aiReports/$_sessionA').set({
      'sessionId': _sessionA,
      'kind': 'final',
      'atSec': 3600,
      'startedAt': Timestamp.fromDate(_riyadh(20, 8)),
      'json': jsonEncode(_reportZero()),
    });
    _tall(w);
    await w.pumpWidget(_screen(db, ar: true));
    await settle(w);
    expect(_text(w, const Key('ai-row-AF/AFL (رجفان أو رفرفة أذينية)')), '— · 0 دقيقة');
    expect(_text(w, const Key('ai-row-PVC burden (نسبة الضربات البطينية)')), '—');
    for (final k in exampleKinds) {
      expect(find.descendant(of: find.byKey(Key('strip-$k')), matching: find.text('لا يوجد')), findsOneWidget,
          reason: k);
    }
    await endTest(w);
  });

  testWidgets('D5 the example strips', (w) async {
    // Expected (before the first run): pure: PVC, couplet and NSVT ready,
    // PVC's strip the 08:30 one (pvc0830); triplet, bigeminy, trigeminy and
    // PAC not yet. Screen: those four rows say "المقطع لسا ما وصل" and no
    // row says "لا يوجد"; tapping the PVC row opens RecordingScreen,
    // read-only, on pvc0830.
    // Result: as expected, first run (27 Dec 2026).
    final r = _fixture;
    expect([for (final k in ['PVC', 'couplet', 'NSVT']) r.stripState(k)], everyElement(StripState.ready));
    expect(r.strips['PVC']!.id, 'pvc0830');
    expect([for (final k in ['triplet', 'bigeminy', 'trigeminy', 'PAC']) r.stripState(k)],
        everyElement(StripState.notYet));
    _tall(w);
    await w.pumpWidget(_screen(await _db(), ar: true));
    await settle(w);
    for (final k in ['triplet', 'bigeminy', 'trigeminy', 'PAC']) {
      expect(find.descendant(of: find.byKey(Key('strip-$k')), matching: find.text('المقطع لسا ما وصل')),
          findsOneWidget, reason: k);
    }
    expect(find.text('لا يوجد'), findsNothing);
    await w.tap(find.byKey(const Key('strip-PVC')));
    await settle(w);
    final screen = w.widget<RecordingScreen>(find.byType(RecordingScreen));
    expect((screen.readOnly, screen.recording.id), (true, 'pvc0830'));
    await endTest(w);
  });

  testWidgets('D6 the screen, Arabic and English, and the caregiver', (w) async {
    // Expected (before the first run): in each language the section is
    // there, under the existing numbers (a daily document for 20 December
    // makes them show), with: the covered line, the in-progress line, the
    // unreadable line, the hours line, the 11 rows with the values below
    // (no sustained VT row), the one alert, the small-signal note (not the
    // wide-baseline one), and the note at the end. The caregiver: the
    // Reports card says 'النبض و HRV، وتحليل النظم الآلي مع مقاطع ECG', and
    // the Reports screen it opens (the week ending today, the fixture moved
    // into it) shows the same 11 rows and the note.
    // Result: as expected, first run (27 Dec 2026).
    for (final ar in [true, false]) {
      final s = ar ? _ar : _en;
      final rows = ar ? _rowsAr : _rowsEn;
      final db = await _db();
      await db.doc('users/$_pid/daily/20261220').set(
          {'dayKey': '20261220', 'hrAvg': 72, 'hrMin': 55, 'hrMax': 120, 'monitoredMin': 960});
      _tall(w);
      await w.pumpWidget(_screen(db, ar: ar));
      await settle(w);
      expect(find.text(s['title']!), findsOneWidget);
      final stat = find.text(ar ? 'متوسط النبض' : 'Avg heart rate');
      expect(w.getTopLeft(find.byKey(const Key('ai-section'))).dy, greaterThan(w.getTopLeft(stat).dy));
      expect(_text(w, const Key('ai-covered')), s['covered']);
      expect(find.text(s['inProgress']!), findsOneWidget);
      expect(find.text(s['unreadable']!), findsOneWidget);
      expect(_text(w, const Key('ai-hours')), s['hours']);
      for (final MapEntry(:key, :value) in rows.entries) {
        expect(_text(w, Key('ai-row-$key')), value, reason: key);
      }
      expect(find.byWidgetPredicate((x) => x.key is ValueKey<String> &&
          (x.key as ValueKey<String>).value.startsWith('ai-row-')), findsNWidgets(11));
      expect([for (final e in w.widgetList<Text>(find.byKey(const Key('ai-alert')))) e.data], [s['alert']]);
      expect(_text(w, const Key('ai-small-signal')), s['small']);
      expect(find.byKey(const Key('ai-baseline-wide')), findsNothing);
      expect(_text(w, const Key('ai-note')), s['note']);
      await endTest(w);
    }

    // the caregiver: the fixture moved so that 20 December 00:00 Riyadh is
    // five days before today
    final today = Riyadh.dateOf(DateTime.now());
    final shift = Riyadh.midnight(today.subtract(const Duration(days: 5))).difference(_riyadh(20, 0));
    final db = await _db(shift: shift);
    _tall(w);
    await w.pumpWidget(app(CaregiverPatientScreen(
        link: link(_pid, 'Aisha Test'), isArabic: true, links: FakeLinks([link(_pid, 'Aisha Test')]), db: db)));
    await settle(w);
    expect(find.text('النبض و HRV، وتحليل النظم الآلي مع مقاطع ECG'), findsOneWidget);
    await w.tap(find.text('التقارير'));
    await settle(w);
    expect(find.byType(ReportsScreen), findsOneWidget);
    for (final MapEntry(:key, :value) in _rowsAr.entries) {
      expect(_text(w, Key('ai-row-$key')), value, reason: 'caregiver: $key');
    }
    expect(_text(w, const Key('ai-note')), _ar['note']);
    await endTest(w);
  });

  test('D7 the PDF, Arabic and English', () async {
    // Expected (before the first run): with the fixture and the V1 strip
    // fixture as the PVC, couplet and NSVT strips, in each language: the PDF
    // builds (starts %PDF); it has exactly 1 landscape page (the 3 strip
    // panels, one 10 s row each), after the portrait page(s); the panels
    // are PVC, couplet, NSVT, in that order. The section's lines (aiLines)
    // start with its title, hold the covered line, the hours line, the 11
    // rows with the screen's values, the alert, each kind's strip line
    // (PVC, couplet, NSVT on the strip pages with their times; triplet,
    // bigeminy, trigeminy, PAC "المقطع لسا ما وصل" / "Strip not received
    // yet"), the small-signal note, and end with the note. With the PVC
    // strip not downloaded (null), it still builds with 1 landscape page.
    // Without the analysis, the report has the same pages as before (1).
    // Result (first run, 27 Dec 2026): failed: 2 landscape pages, not 1.
    // The third panel (NSVT) was split: its title on page 3, its ECG row on
    // page 4. The checks before it passed. Stopped and reported.
    // Second run (27 Dec 2026), with approval: each panel kept whole
    // (pw.Inseparable) and the strip pages in the recording PDF's design
    // (margins 20, 40 mm rows): failed on the same check, 2 landscape
    // pages: 3 panels do not fit one page in that design, so the PVC and
    // couplet panels are on the first and the NSVT panel on the second,
    // each whole. Every other check passed. Stopped and reported before
    // changing the expected result.
    // Expected changed, with approval (27 Dec 2026). Old: exactly 1
    // landscape page with the 3 panels. New: exactly 2 landscape pages, the
    // PVC and couplet panels on the first, the NSVT panel on the second.
    // Why: in the recording PDF's design (margins 20, 40 mm rows), a panel
    // needs about 175 pt and only about 160 pt is left under two, and a
    // panel is never split. Checked by the drawing on each landscape page:
    // the three strips are the same fixture, so the first page draws
    // exactly twice the line segments of the second; the order is
    // panelKinds'. With the PVC strip not downloaded (a title and a line),
    // the three panels fit one landscape page: 1, as before.
    // Result (third run, 27 Dec 2026): as expected.
    final strip = EcgRecordingData.parse(
        File('../munji-backend2/functions/test/fixtures/strip_v2_fixture.ecg').readAsBytesSync())!;
    final summary = ReportSummary(_week, [for (var i = 0; i < 7; i++) ReportBucket(start: _week.first.add(Duration(days: i)))]);
    final out = Platform.environment['MUNJI_PDF_OUT'];
    int landscape(List<int> b) =>
        RegExp(r'/MediaBox\s*\[\s*0\s+0\s+841\.8\d*\s+595\.2\d*\s*\]').allMatches(String.fromCharCodes(b)).length;
    int pages(List<int> b) => RegExp(r'/Type\s*/Page[^s]').allMatches(String.fromCharCodes(b)).length;
    // the line segments each landscape page draws, in page order
    List<int> landscapeLines(List<int> b) {
      final text = latin1.decode(b);
      final objects = {
        for (final m in RegExp(r'(\d+) 0 obj(.*?)endobj', dotAll: true).allMatches(text))
          int.parse(m.group(1)!): (m.start, m.group(2)!),
      };
      final out = <(int, int)>[];
      for (final (start, body) in objects.values) {
        if (!body.contains('/Type/Page') || body.contains('/Type/Pages')) continue;
        if (!RegExp(r'/MediaBox\[0 0 841').hasMatch(body)) continue;
        final contents = objects[int.parse(RegExp(r'/Contents\s*(\d+) 0 R').firstMatch(body)!.group(1)!)]!.$2;
        final m = RegExp(r'stream\r?\n(.*)\r?\nendstream', dotAll: true).firstMatch(contents)!;
        final raw = latin1.decode(zlib.decode(latin1.encode(m.group(1)!)));
        out.add((start, RegExp(r'\sl\b').allMatches(raw).length));
      }
      out.sort((a, b) => a.$1.compareTo(b.$1));
      return [for (final (_, n) in out) n];
    }

    expect(ReportPdf.panelKinds(_fixture), ['PVC', 'couplet', 'NSVT']);
    for (final ar in [true, false]) {
      final s = ar ? _ar : _en;
      final lines = ReportPdf.aiLines(_fixture, arabic: ar).map((l) => l.toString()).toList();
      expect(lines.first, s['title']);
      expect(lines.last, s['note']);
      for (final k in ['covered', 'inProgress', 'unreadable', 'hours', 'alert', 'small']) {
        expect(lines, contains(s[k]), reason: k);
      }
      final rows = ar ? _rowsAr : _rowsEn;
      expect([for (final l in ReportPdf.aiLines(_fixture, arabic: ar)) if (l.kind == AiPdfLineKind.row) l.toString()],
          [for (final MapEntry(:key, :value) in rows.entries) '$key: $value']);
      final stripLines = ar
          ? [
              'PVC (ضربات بطينية مبكرة): مقطع 20 ديسمبر 08:30، في صفحات المقاطع',
              'Couplet (ضربتين متتاليتين): مقطع 20 ديسمبر 10:00، في صفحات المقاطع',
              'Triplet (ثلاث ضربات متتالية): المقطع لسا ما وصل',
              'NSVT (تسرّع بطيني قصير): مقطع 20 ديسمبر 11:00، في صفحات المقاطع',
              'Bigeminy (تناوب ثنائي): المقطع لسا ما وصل',
              'Trigeminy (تناوب ثلاثي): المقطع لسا ما وصل',
              'PAC (ضربات أذينية مبكرة): المقطع لسا ما وصل',
            ]
          : [
              'PVC: strip at 20 Dec 08:30, on the strip pages',
              'Couplet: strip at 20 Dec 10:00, on the strip pages',
              'Triplet: Strip not received yet',
              'NSVT: strip at 20 Dec 11:00, on the strip pages',
              'Bigeminy: Strip not received yet',
              'Trigeminy: Strip not received yet',
              'PAC: Strip not received yet',
            ];
      for (final l in stripLines) {
        expect(lines, contains(l));
      }

      final bytes = await ReportPdf.build(
        summary: summary,
        patientName: 'Test',
        arabic: ar,
        generatedAt: _riyadh(27, 9),
        ai: _fixture,
        stripData: {'PVC': strip, 'couplet': strip, 'NSVT': strip},
      );
      expect(String.fromCharCodes(bytes.sublist(0, 4)), '%PDF');
      expect(landscape(bytes), 2);
      final segments = landscapeLines(bytes);
      expect(segments.length, 2);
      expect(segments[1], greaterThan(0));
      expect(segments[0], 2 * segments[1]);
      expect(pages(bytes), greaterThan(1));

      final failed = await ReportPdf.build(
        summary: summary,
        patientName: 'Test',
        arabic: ar,
        generatedAt: _riyadh(27, 9),
        ai: _fixture,
        stripData: {'PVC': null, 'couplet': strip, 'NSVT': strip},
      );
      expect(landscape(failed), 1);

      final plain = await ReportPdf.build(
          summary: summary, patientName: 'Test', arabic: ar, generatedAt: _riyadh(27, 9));
      expect(pages(plain), 1);
      expect(landscape(plain), 0);

      if (out != null) {
        final lang = ar ? 'ar' : 'en';
        File('$out/report_$lang.pdf').writeAsBytesSync(bytes);
        File('$out/report_pvc_failed_$lang.pdf').writeAsBytesSync(failed);
        File('$out/report_plain_$lang.pdf').writeAsBytesSync(plain);
      }
    }
  });

  test('D9 mixed text in the Arabic PDF is drawn in pieces', () {
    // Expected (before the first run): each string below splits into these
    // pieces, in reading order (ltr(...) a left-to-right piece, the rest in
    // the page's direction); and no piece of any line of the fixture's
    // Arabic section, nor of the strip pages' footer, holds both an Arabic
    // letter and a Latin letter or a digit.
    // Result: as expected, first run (27 Dec 2026).
    String show(String s) => ReportPdf.pieces(s).map((p) => p.toString()).join(' | ');
    expect(show('PVC (ضربات بطينية مبكرة)'), 'ltr(PVC) | (ضربات بطينية مبكرة)');
    expect(show('2 · أطول 8 ضربات · أسرع 160 bpm'),
        'ltr(2) | · | أطول | ltr(8) | ضربات | · | أسرع | ltr(160 bpm)');
    expect(show('20 ديسمبر 20:00 · توقف قصير في النبض (pause)'),
        'ltr(20) | ديسمبر | ltr(20:00) | · | توقف قصير في النبض | ltr((pause))');
    expect(show('الوقت المشمول: من 20 ديسمبر 08:00 إلى 22 ديسمبر 10:00، مستمرة'),
        'الوقت المشمول: من | ltr(20) | ديسمبر | ltr(08:00) | إلى | ltr(22) | ديسمبر | ltr(10:00) | ، | مستمرة');
    expect(show('قطب واحد من لاصقة منجي، 25 mm/s. النبضة المستطيلة في بداية كل سطر = 1 mV.'),
        'قطب واحد من لاصقة منجي، | ltr(25 mm/s) | . | النبضة المستطيلة في بداية كل سطر | = | ltr(1 mV) | .');
    expect(show('9.3%  ≥5%'), 'ltr(9.3% ≥5%)');
    bool arabic(String s) => s.runes.any((c) => c >= 0x0620 && c <= 0x06FF);
    bool latinOrDigit(String s) => RegExp(r'[A-Za-z0-9]').hasMatch(s);
    final texts = [
      for (final l in ReportPdf.aiLines(_fixture, arabic: true)) ...[l.text, if (l.value != null) l.value!],
      'قطب واحد من لاصقة منجي، 25 mm/s. النبضة المستطيلة في بداية كل سطر = 1 mV.',
    ];
    for (final t in texts) {
      for (final p in ReportPdf.pieces(t)) {
        expect(arabic(p.text) && latinOrDigit(p.text), isFalse, reason: '$t -> ${p.text}');
      }
    }
  });
}
