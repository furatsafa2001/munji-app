import 'dart:io';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/l10n/alert_strings.dart';
import 'package:munji_app/l10n/sos_strings.dart';
import 'package:munji_app/screens/patient_alert_screen.dart';
import 'package:munji_app/screens/sos_screen.dart';
import 'package:munji_app/services/alert_service.dart';
import 'package:munji_app/services/sos_service.dart';
import 'package:munji_app/theme/munji_theme.dart';
import 'package:munji_app/widgets/munji_buttons.dart';

void main() {
  const t = SosStrings(true);

  // The real font: the one of the tests is far wider.
  setUpAll(() async {
    final font = FontLoader('Tajawal');
    for (final f in ['Regular', 'Medium', 'Bold', 'ExtraBold']) {
      font.addFont(
        File('assets/fonts/Tajawal-$f.ttf')
            .readAsBytes()
            .then(ByteData.sublistView),
      );
    }
    await font.load();
    // English asks for Inter, which the app does not carry, so an Android
    // phone shows its own Roboto.
    final roboto = FontLoader('Inter');
    final dir =
        '${Platform.environment['FLUTTER_ROOT']}/bin/cache/artifacts/material_fonts';
    for (final f in ['Regular', 'Medium', 'Bold']) {
      roboto.addFont(
        File('$dir/Roboto-$f.ttf').readAsBytes().then(ByteData.sublistView),
      );
    }
    await roboto.load();
  });

  Future<void> show(
    WidgetTester w,
    Widget home, {
    bool ar = true,
    bool still = false,
    Size size = const Size(360, 740),
  }) {
    w.view.physicalSize = size;
    w.view.devicePixelRatio = 1;
    addTearDown(w.view.reset);
    final locale = Locale(ar ? 'ar' : 'en');
    return w.pumpWidget(
      MaterialApp(
        theme: munjiTheme(locale),
        locale: locale,
        supportedLocales: const [Locale('ar'), Locale('en')],
        localizationsDelegates: const [
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(disableAnimations: still),
          child: child!,
        ),
        home: home,
      ),
    );
  }

  Widget button({VoidCallback? onPressed}) => Scaffold(
    bottomNavigationBar: MunjiActionZone(
      children: [
        MunjiBigButton(
          text: 'نص',
          icon: Icons.call_rounded,
          onPressed: onPressed ?? () {},
        ),
      ],
    ),
  );

  final big = find.byType(MunjiBigButton);
  ShapeBorder shapeOf(WidgetTester w) => w
      .widget<Material>(
        find.descendant(of: big, matching: find.byType(Material)),
      )
      .shape!;
  double scaleOf(WidgetTester w) => w
      .widget<Transform>(
        find.descendant(of: big, matching: find.byType(Transform)).first,
      )
      .transform
      .getMaxScaleOnAxis();
  double widthOf(WidgetTester w) =>
      w.getRect(big).width *
      w
          .widget<Transform>(
            find.descendant(of: big, matching: find.byType(Transform)).first,
          )
          .transform
          .entry(0, 0);

  for (final ar in [true, false]) {
    testWidgets('every kind of button is in Tajawal (${ar ? 'ar' : 'en'})', (
      w,
    ) async {
      await show(
        w,
        Scaffold(
          body: Column(
            children: [
              ElevatedButton(onPressed: () {}, child: const Text('a')),
              FilledButton(onPressed: () {}, child: const Text('b')),
              FilledButton.tonal(onPressed: () {}, child: const Text('c')),
              OutlinedButton(onPressed: () {}, child: const Text('d')),
              TextButton(onPressed: () {}, child: const Text('e')),
              TextButton(
                style: TextButton.styleFrom(foregroundColor: Colors.red),
                onPressed: () {},
                child: const Text('f', style: MunjiText.h3),
              ),
            ],
          ),
        ),
        ar: ar,
      );
      for (final s in ['a', 'b', 'c', 'd', 'e', 'f']) {
        final text = w.widget<RichText>(
          find.descendant(of: find.text(s), matching: find.byType(RichText)),
        );
        expect(text.text.style!.fontFamily, 'Tajawal', reason: s);
      }
    });

    testWidgets(
      'its place, its size, and the text in the middle (${ar ? 'ar' : 'en'})',
      (w) async {
        await show(w, button(), ar: ar);
        final r = w.getRect(big);
        expect(r, const Rect.fromLTRB(16, 740 - 16 - 64, 360 - 16, 740 - 16));
        expect(w.getCenter(find.text('نص')).dx, moreOrLessEquals(r.center.dx));
        final icon = w.getCenter(find.byIcon(Icons.call_rounded));
        expect(icon.dx, moreOrLessEquals(ar ? r.right - 32 : r.left + 32));
        expect(icon.dy, moreOrLessEquals(r.center.dy));
      },
    );
  }

  testWidgets('pressed: corners of 20 and 0.98, and back', (w) async {
    await show(w, button());
    expect(shapeOf(w), const StadiumBorder());
    final g = await w.startGesture(w.getCenter(big));
    await w.pump(const Duration(milliseconds: 150)); // it is a press
    await w.pump();
    await w.pump(const Duration(milliseconds: 90));
    expect(widthOf(w) / w.getRect(big).width, inExclusiveRange(0.98, 1));
    await w.pump(const Duration(milliseconds: 90));
    expect(widthOf(w) / w.getRect(big).width, moreOrLessEquals(0.98));
    expect(
      shapeOf(w)
          .getOuterPath(const Rect.fromLTWH(0, 0, 328, 64))
          .contains(const Offset(7, 7)),
      isTrue,
    ); // outside a capsule, inside corners of 20
    await g.up();
    await w.pumpAndSettle();
    expect(shapeOf(w), const StadiumBorder());
    expect(scaleOf(w), 1);
  });

  testWidgets('reduced motion: pressing moves nothing, and still works', (
    w,
  ) async {
    var pressed = 0;
    await show(w, button(onPressed: () => pressed++), still: true);
    final g = await w.startGesture(w.getCenter(big));
    await w.pump(const Duration(milliseconds: 150));
    await w.pump(const Duration(milliseconds: 200));
    expect(widthOf(w), w.getRect(big).width);
    expect(shapeOf(w), const StadiumBorder());
    await g.up();
    expect(pressed, 1);
    await w.pumpAndSettle();
  });

  testWidgets('disabled while pressed: no error, and it looks so', (w) async {
    var on = true;
    late StateSetter set;
    await show(
      w,
      StatefulBuilder(
        builder: (context, s) {
          set = s;
          return Scaffold(
            body: MunjiBigButton(
              text: 'نص',
              icon: Icons.call_rounded,
              onPressed: on ? () {} : null,
            ),
          );
        },
      ),
    );
    final g = await w.startGesture(w.getCenter(big));
    await w.pump(const Duration(milliseconds: 150));
    set(() => on = false);
    await w.pumpAndSettle();
    expect(w.takeException(), isNull);
    expect(shapeOf(w), const StadiumBorder());
    await g.up();
  });

  testWidgets('the keyboard gets there, with a ring of 3', (w) async {
    await show(w, button());
    final rings = <Color>[];
    final ring = find.descendant(
      of: big,
      matching: find.byWidgetPredicate(
        (x) =>
            x is CustomPaint && '${x.foregroundPainter}'.contains('_FocusRing'),
      ),
    );
    expect(ring, findsNothing);
    await w.sendKeyEvent(LogicalKeyboardKey.tab);
    await w.pump();
    expect(ring, findsOneWidget);
    expect(
      ring,
      paints..everything((method, args) {
        if (method != #drawPath) return true;
        final p = args[1] as Paint;
        if (p.style == PaintingStyle.stroke && p.strokeWidth == 3) {
          rings.add(p.color);
        }
        return true;
      }),
    );
    expect(rings, [isSameColorAs(MunjiColors.calm)]);
  });

  // ------------------------------------------------------- the two screens

  void oneFilled(WidgetTester w) => expect(
    w
        .widgetList<MunjiBigButton>(big)
        .where((b) => b.kind == MunjiButtonKind.danger),
    hasLength(1),
  );

  Future<PatientAlertSession> question(
    WidgetTester w, {
    bool ar = true,
    bool still = false,
    Size size = const Size(360, 740),
  }) async {
    final s = PatientAlertSession(
      PatientAlert(
        eventId: 'e',
        patientId: 'p',
        kind: 'pause',
        tier: AlertTier.urgent,
        detectedAt: DateTime.now(),
      ),
    );
    await show(
      w,
      PatientAlertScreen(isArabic: ar, session: s),
      ar: ar,
      still: still,
      size: size,
    );
    return s;
  }

  double halo(WidgetTester w) => w
      .widget<ScaleTransition>(
        find.descendant(
          of: find.byWidgetPredicate((x) => '${x.runtimeType}' == '_Countdown'),
          matching: find.byType(ScaleTransition),
        ),
      )
      .scale
      .value;

  testWidgets('the halo: four seconds there and back; one filled button', (
    w,
  ) async {
    final s = await question(w);
    oneFilled(w);
    expect(halo(w), 1);
    await w.pump(const Duration(seconds: 1));
    expect(halo(w), inExclusiveRange(1.05, 1.25));
    await w.pump(const Duration(milliseconds: 990));
    expect(halo(w), greaterThan(1.24));
    await w.pump(const Duration(milliseconds: 2000));
    expect(halo(w), lessThan(1.01));
    s.close();
  });

  for (final (size, ar) in const [
    (Size(360, 740), true),
    (Size(360, 740), false),
    (Size(390, 844), true),
    (Size(390, 844), false),
  ]) {
    final name = '$size ${ar ? 'ar' : 'en'}';
    testWidgets('every symptom shows without scrolling on $name', (w) async {
      w.view.padding = const FakeViewPadding(top: 24, bottom: 48);
      w.view.viewPadding = const FakeViewPadding(top: 24, bottom: 48);
      final s = await question(w, ar: ar, size: size);
      final last = find.text(
        AlertStrings(ar).symptoms.last.$2,
        skipOffstage: false,
      );
      final bottom = w.getRect(last).bottom;
      final zone = w.getRect(find.byType(MunjiActionZone)).top;
      debugPrint('$name: the list ends at $bottom, the buttons at $zone');
      expect(bottom, lessThanOrEqualTo(zone));
      s.close();
    });
  }

  testWidgets('reduced motion: the halo is still', (w) async {
    final s = await question(w, still: true);
    for (var i = 0; i < 4; i++) {
      await w.pump(const Duration(milliseconds: 700));
      expect(halo(w), 1);
    }
    s.close();
  });

  testWidgets('the two steps show only what is true', (w) async {
    final db = FakeFirebaseFirestore();
    final state = ValueNotifier(SosSendState.sending);
    final at = DateTime.now();
    await db.doc('users/p').set({
      'patient': {
        'caregiverIds': ['c'],
      },
    });
    await show(
      w,
      SosScreen(
        isArabic: true,
        alert: SosAlert(eventId: 'e', patientId: 'p', detectedAt: at),
        state: state,
        watch: SosWatch(db: db),
        call: () async => true,
      ),
    );
    await w.pump();
    for (final s in [
      SosSendState.sending,
      SosSendState.failed,
      SosSendState.expired,
    ]) {
      state.value = s;
      await w.pump();
      for (final x in [t.stepSent, t.stepTaken, t.waiting]) {
        expect(find.text(x), findsNothing, reason: '$s');
      }
    }
    state.value = SosSendState.sent;
    await w.pump();
    oneFilled(w);
    expect(find.text(t.waiting), findsOneWidget);
    expect(find.text(t.when(at)), findsOneWidget);
    expect(find.byIcon(Icons.check_rounded), findsOneWidget);

    final taken = at.add(const Duration(minutes: 3));
    await db.doc('users/p/events/e').set({
      'ack': {'by': 'c', 'byName': 'سارة', 'at': Timestamp.fromDate(taken)},
    });
    await w.pump();
    await w.pump();
    expect(find.text(t.acked('سارة')), findsOneWidget);
    expect(find.text(t.waiting), findsNothing);
    expect(find.text('سارة، ${t.when(taken)}'), findsOneWidget);
    expect(find.byIcon(Icons.check_rounded), findsNWidgets(2));

    // a server that sends no name and no time
    await db.doc('users/p/events/e').set({
      'ack': {'by': 'c'},
    });
    await w.pump();
    await w.pump();
    expect(find.text(t.acked('')), findsOneWidget);
    expect(find.byIcon(Icons.check_rounded), findsNWidgets(2));
  });

  testWidgets('no caregiver: nobody is waited for', (w) async {
    final db = FakeFirebaseFirestore();
    await db.doc('users/p').set({
      'patient': {'caregiverIds': <String>[]},
    });
    await show(
      w,
      SosScreen(
        isArabic: true,
        alert: SosAlert(
          eventId: 'e',
          patientId: 'p',
          detectedAt: DateTime.now(),
        ),
        state: ValueNotifier(SosSendState.sent),
        watch: SosWatch(db: db),
      ),
    );
    await w.pump();
    await w.pump();
    expect(find.text(t.noCaregiver), findsOneWidget);
    expect(find.text(t.waiting), findsNothing);
    expect(find.text(t.stepTaken), findsNothing);
  });

  test('contrast of every pair', () {
    double ratio(Color a, Color b) {
      final l = [a.computeLuminance(), b.computeLuminance()]..sort();
      return (l[1] + 0.05) / (l[0] + 0.05);
    }

    for (final (name, a, b) in [
      ('text', MunjiColors.alertText, MunjiColors.alertBg),
      ('second text', MunjiColors.alertText2, MunjiColors.alertBg),
      ('danger button', Colors.white, MunjiColors.alertDanger),
      ('tonal button, back', MunjiColors.calm, MunjiColors.calmBg),
      ('seconds', MunjiColors.attention, MunjiColors.attentionBg),
      ('notice', MunjiColors.attention, MunjiColors.alertBg),
      ('cancel', MunjiColors.danger700, Colors.white),
    ]) {
      debugPrint('$name ${ratio(a, b).toStringAsFixed(2)}');
      expect(ratio(a, b), greaterThanOrEqualTo(4.5), reason: name);
    }
    for (final (name, a, b) in [
      ('symptom icon', MunjiColors.attentionIcon, MunjiColors.alertBg),
      ('notice icon', MunjiColors.attentionIcon, MunjiColors.attentionBg),
      ('guidance icon, focus ring', MunjiColors.calm, MunjiColors.alertBg),
      ('danger icon', MunjiColors.alertDanger, MunjiColors.alertDangerBg),
      (
        'danger button on the page',
        MunjiColors.alertDanger,
        MunjiColors.alertBg,
      ),
    ]) {
      debugPrint('$name ${ratio(a, b).toStringAsFixed(2)}');
      expect(ratio(a, b), greaterThanOrEqualTo(3), reason: name);
    }
  });
}
