import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/screens/meds_screen.dart';
import 'package:munji_app/services/med_alarms.dart';
import 'package:munji_app/theme/munji_theme.dart';

void main() {
  late FakeFirebaseFirestore db;
  late MedAlarmRepository repo;
  setUp(() {
    db = FakeFirebaseFirestore();
    repo = MedAlarmRepository(db: db);
  });

  Future<void> open(WidgetTester t, {bool ar = true, double scale = 1}) async {
    t.view.physicalSize = const Size(360, 740);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final locale = Locale(ar ? 'ar' : 'en');
    await t.pumpWidget(MaterialApp(
      theme: munjiTheme(locale),
      locale: locale,
      supportedLocales: const [Locale('ar'), Locale('en')],
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)),
        child: child!,
      ),
      home: MedsScreen(
          isArabic: ar, patientId: 'p', fullName: 'X', repository: repo, uid: 'c'),
    ));
    await t.pumpAndSettle();
  }

  Future<void> tapText(WidgetTester t, String text) async {
    if (find.text(text).evaluate().isEmpty) {
      await t.dragUntilVisible(
          find.text(text), find.byType(ListView).last, const Offset(0, -100));
    }
    await t.ensureVisible(find.text(text).last);
    await t.pumpAndSettle();
    await t.tap(find.text(text).last);
    await t.pumpAndSettle();
  }

  Future<Map<String, dynamic>?> stored(String key) async =>
      (await db.doc('medAlarms/p_$key').get()).data();

  Future<void> seed() => repo.add(
        patientId: 'p',
        uid: 'p',
        role: 'patient',
        draft: const MedDraft(
            medName: 'Aspirin 100 mg', dose: 'حبة', timeLocal: '20:05', repeatDays: [0, 3]),
      );

  testWidgets('caregiver adds a medicine', (t) async {
    await open(t);
    expect(find.text('لا توجد أدوية بعد'), findsOneWidget);
    await tapText(t, 'إضافة دواء');
    await tapText(t, 'حفظ');
    expect(find.text('اكتب اسم الدواء.'), findsOneWidget);
    await t.enterText(find.byType(TextField).first, 'أوميغا');
    await tapText(t, 'الأحد');
    await tapText(t, 'حفظ');
    expect(find.text('أوميغا'), findsOneWidget);
    final d = (await stored('اوميغا'))!;
    expect(d['repeatDays'], [1, 2, 3, 4, 5, 6]);
    expect([d['patientId'], d['createdBy'], d['createdByRole']], ['p', 'c', 'caregiver']);
  });

  testWidgets('a duplicate offers the existing one', (t) async {
    await seed();
    await open(t);
    expect(find.text('8:05 م'), findsOneWidget);
    expect(find.text('الأحد، الأربعاء'), findsOneWidget);
    await tapText(t, 'إضافة دواء');
    await t.enterText(find.byType(TextField).first, 'aspirin 100mg');
    await tapText(t, 'حفظ');
    expect(find.text('هذا الدواء مضاف من قبل'), findsOneWidget);
    await tapText(t, 'افتح الموجود');
    expect(find.text('تعديل الدواء'), findsOneWidget);
    expect(find.text('Aspirin 100 mg'), findsOneWidget);
    expect((await stored('aspirin100mg'))!['medName'], 'Aspirin 100 mg');
  });

  testWidgets('switch, rename refused, delete after a question', (t) async {
    await seed();
    await open(t);
    await t.tap(find.byType(Switch));
    await t.pumpAndSettle();
    expect((await stored('aspirin100mg'))!['enabled'], isFalse);

    await tapText(t, 'Aspirin 100 mg');
    await t.enterText(find.byType(TextField).first, 'Omega');
    await tapText(t, 'حفظ');
    expect(find.textContaining('دواء مختلف'), findsOneWidget);

    await tapText(t, 'حذف الدواء');
    await tapText(t, 'إلغاء');
    expect(await stored('aspirin100mg'), isNotNull);
    await tapText(t, 'حذف الدواء');
    await tapText(t, 'حذف');
    expect(await stored('aspirin100mg'), isNull);
    expect(find.text('لا توجد أدوية بعد'), findsOneWidget);
  });

  for (final ar in [true, false]) {
    testWidgets('large text fits and targets are 48 or more (${ar ? 'ar' : 'en'})', (t) async {
      await seed();
      await open(t, ar: ar, scale: 1.6);
      await expectLater(t, meetsGuideline(androidTapTargetGuideline));
      await tapText(t, 'Aspirin 100 mg');
      await expectLater(t, meetsGuideline(androidTapTargetGuideline));
      expect(t.takeException(), isNull);
    });
  }

  test('time text', () {
    expect(medTimeText(0, 5, false), '12:05 AM');
    expect(medTimeText(12, 0, true), '12:00 م');
    expect(medTimeText(13, 30, false), '1:30 PM');
  });
}
