import 'dart:async';
import 'dart:convert';

import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/l10n/article_strings.dart';
import 'package:munji_app/screens/articles_screen.dart';
import 'package:munji_app/screens/caregiver_screens.dart';
import 'package:munji_app/screens/home_screen.dart';
import 'package:munji_app/services/account_service.dart';
import 'package:munji_app/services/articles_service.dart';
import 'package:munji_app/widgets/sos_bar.dart';
import 'package:munji_app/widgets/with_sos.dart';
import 'package:url_launcher/url_launcher.dart';

import 'support/articles_fakes.dart';
import 'support/w1_fakes.dart';

/// A7-A13: the health articles page, its cards, and its row on both home
/// screens. The site, the saved copy and the browser are fakes; pictures
/// do not load in tests, so the cards show their placeholder.
void main() {
  const ar = ArticleStrings(true);
  const en = ArticleStrings(false);
  late MemoryStore store;

  setUp(() async {
    store = MemoryStore();
    await freshDevice();
  });

  final realTitles = [
    for (final a in (jsonDecode(realFeed()) as Map)['articles'] as List)
      (a as Map)['title'] as String
  ];
  final firstUrl =
      Uri.parse('https://munji.co/articles/heart-attack-warning-signs.html');

  ArticlesService service(FakeSite site) => ArticlesService(fetch: site.call, store: store);

  Widget page(FakeSite site,
          {bool arabic = true, FakeOpener? opener, double scale = 1.0}) =>
      app(
        Builder(
          builder: (c) => MediaQuery(
            data: MediaQuery.of(c).copyWith(textScaler: TextScaler.linear(scale)),
            child: ArticlesScreen(
              isArabic: arabic,
              service: service(site),
              opener: (opener ?? FakeOpener()).call,
            ),
          ),
        ),
        ar: arabic,
      );

  Finder card(String title) =>
      find.ancestor(of: find.text(title), matching: find.byType(ArticleCard));

  Future<void> showCard(WidgetTester w, String title) async {
    await w.scrollUntilVisible(find.text(title), 200,
        scrollable: find.byType(Scrollable).first);
    await w.pump();
  }

  testWidgets('A7 the reading time line on the cards', (w) async {
    // Expected (before the first run): cards with 1, 2, 3, 10, 11 minutes
    // show "دقيقة", "دقيقتان", "3 دقائق", "10 دقائق", "11 دقيقة"; the card
    // with none shows no reading time line (5 clock icons for 6 cards).
    // Result: as expected, first run (1 Jan 2027).
    phone(w, const Size(360, 4000));
    final minutes = [1, 2, 3, 10, 11, null];
    final feed = feedOf([
      for (var i = 0; i < minutes.length; i++)
        entry('m$i', change: {'reading_minutes': minutes[i]}),
    ]);
    await w.pumpWidget(page(FakeSite([ok(feed)])));
    await settle(w);
    expect(find.byType(ArticleCard), findsNWidgets(6));
    for (final text in ['دقيقة', 'دقيقتان', '3 دقائق', '10 دقائق', '11 دقيقة']) {
      expect(find.text(text), findsOneWidget, reason: text);
    }
    expect(find.byIcon(Icons.schedule_rounded), findsNWidgets(5));
    await endTest(w);
  });

  testWidgets('A8 Arabic: 7 cards; a tap opens the page in the in-app browser, '
      'then the browser, then a SnackBar', (w) async {
    // Expected (before the first run): in Arabic, with the real file, the 7
    // titles are on cards, in the file's order; the first card's
    // semantics are its title and "4 دقائق". A tap calls the opener once,
    // with the article's page and inAppBrowserView. When that answers
    // false: a second call, externalApplication, and no SnackBar. When
    // both fail (false, then an error): the SnackBar "تعذّر فتح المقال.".
    // Result: first run (1 Jan 2027): the titles, order and semantics as
    // expected; then the test's own tap missed the card: it had scrolled
    // back up by dragging, past the top (a pull to refresh), and the tap
    // landed off the card, so the opener was not called. The card is now
    // brought back by jumping the list to the top; the checks are the
    // same. Second run: as expected.
    phone(w);
    final opener = FakeOpener([true]);
    await w.pumpWidget(page(FakeSite([ok(realFeed())]), opener: opener));
    await settle(w);
    expect(find.text(ar.title), findsOneWidget);
    expect(find.text(ar.intro), findsOneWidget);
    expect(find.text(en.inArabic), findsNothing);
    var lastY = double.negativeInfinity;
    for (final title in realTitles) {
      await showCard(w, title);
      expect(card(title), findsOneWidget, reason: title);
      final y = w.getTopLeft(card(title)).dy + w.state<ScrollableState>(find.byType(Scrollable).first).position.pixels;
      expect(y, greaterThan(lastY), reason: 'order: $title');
      lastY = y;
    }
    // back to the top without dragging (a drag past the top is a pull to
    // refresh)
    w.state<ScrollableState>(find.byType(Scrollable).first).position.jumpTo(0);
    await w.pump();
    expect(find.bySemanticsLabel('${realTitles.first}، 4 دقائق'), findsOneWidget);

    await w.tap(card(realTitles.first));
    await w.pump();
    expect(opener.calls, [(firstUrl, LaunchMode.inAppBrowserView)]);
    await endTest(w);

    final fallback = FakeOpener([false, true]);
    await w.pumpWidget(page(FakeSite([ok(realFeed())]), opener: fallback));
    await settle(w);
    await w.tap(card(realTitles.first));
    await settle(w);
    expect(fallback.calls, [
      (firstUrl, LaunchMode.inAppBrowserView),
      (firstUrl, LaunchMode.externalApplication),
    ]);
    expect(find.text(ar.openFailed), findsNothing);
    await endTest(w);

    final failing = FakeOpener([false, StateError('no browser')]);
    await w.pumpWidget(page(FakeSite([ok(realFeed())]), opener: failing));
    await settle(w);
    await w.tap(card(realTitles.first));
    await settle(w);
    expect(failing.calls.map((c) => c.$2),
        [LaunchMode.inAppBrowserView, LaunchMode.externalApplication]);
    expect(find.text(ar.openFailed), findsOneWidget);
    await endTest(w);
  });

  testWidgets('A9 English: English title, the "in Arabic" line, the cards RTL '
      'in the Arabic font', (w) async {
    // Expected (before the first run): with the app in English the title is
    // "Health articles", the intro is the English one, "The articles are in
    // Arabic." shows, and the first card's title is laid out right to left
    // in Tajawal (the app's Arabic font), not in the English one.
    // Result: as expected, first run (1 Jan 2027).
    phone(w);
    await w.pumpWidget(page(FakeSite([ok(realFeed())]), arabic: false));
    await settle(w);
    expect(find.text(en.title), findsOneWidget);
    expect(find.text(en.intro), findsOneWidget);
    expect(find.text(en.inArabic), findsOneWidget);
    final title = find.text(realTitles.first);
    expect(Directionality.of(w.element(title)), TextDirection.rtl);
    expect(Directionality.of(w.element(find.text(en.title))), TextDirection.ltr);
    final paragraph = w.renderObject<RenderParagraph>(title);
    expect(paragraph.text.style?.fontFamily, 'Tajawal');
    expect(paragraph.textDirection, TextDirection.rtl);
    await endTest(w);
  });

  group('A10 the states', () {
    testWidgets('loading the first time, then the list', (w) async {
      // Expected (before the first run): nothing saved and the site not
      // answered yet: a progress indicator and no card; once it answers,
      // the cards and no indicator.
      // Result: as expected, first run (1 Jan 2027).
      phone(w);
      final answer = Completer<FetchReply>();
      await w.pumpWidget(page(FakeSite([answer])));
      await w.pump();
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
      expect(find.byType(ArticleCard), findsNothing);
      answer.complete(ok(realFeed()));
      await settle(w);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.byType(ArticleCard), findsWidgets);
      await endTest(w);
    });

    testWidgets('a saved copy shows at once; the update failing marks it', (w) async {
      // Expected (before the first run): with a saved copy and the site
      // not answered yet, the saved cards show at once, with no indicator
      // and no stale line; when the site then fails (500), the cards stay
      // and the line "هذه آخر نسخة محفوظة، وتعذّر تحديثها الآن." shows.
      // Result: as expected, first run (1 Jan 2027).
      phone(w);
      store.saved = SavedArticles(realFeed(), DateTime(2026, 12, 31));
      final answer = Completer<FetchReply>();
      await w.pumpWidget(page(FakeSite([answer])));
      await w.pump();
      await w.pump();
      expect(find.byType(ArticleCard), findsWidgets);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.text(ar.stale), findsNothing);
      answer.complete(status(500));
      await settle(w);
      expect(find.byType(ArticleCard), findsWidgets);
      expect(find.text(ar.stale), findsOneWidget);
      await endTest(w);
    });

    testWidgets('no copy and no site: the error, and "Try again" asks again', (w) async {
      // Expected (before the first run): nothing saved and the site at 500:
      // "تعذّر تحميل المقالات. يلزم الاتصال بالإنترنت." and the button
      // "إعادة المحاولة"; a tap asks the site a second time, and with it
      // answering the cards show and the error goes.
      // Result: as expected, first run (1 Jan 2027).
      phone(w);
      final site = FakeSite([status(500), ok(realFeed())]);
      await w.pumpWidget(page(site));
      await settle(w);
      expect(find.text(ar.loadFailed), findsOneWidget);
      expect(find.byType(ArticleCard), findsNothing);
      await w.tap(find.text(ar.retry));
      await settle(w);
      expect(site.requests, 2);
      expect(find.text(ar.loadFailed), findsNothing);
      expect(find.byType(ArticleCard), findsWidgets);
      await endTest(w);
    });

    testWidgets('no articles', (w) async {
      // Expected (before the first run): a feed with an empty list shows
      // "لا توجد مقالات حاليًا." and no card; in English "No articles right
      // now.".
      // Result: as expected, first run (1 Jan 2027).
      phone(w);
      await w.pumpWidget(page(FakeSite([ok(feedOf([]))])));
      await settle(w);
      expect(find.text(ar.empty), findsOneWidget);
      expect(find.byType(ArticleCard), findsNothing);
      await endTest(w);
      await w.pumpWidget(page(FakeSite([ok(feedOf([]))]), arabic: false));
      await settle(w);
      expect(find.text(en.empty), findsOneWidget);
      await endTest(w);
    });

    testWidgets('pulling down asks the site again', (w) async {
      // Expected (before the first run): the list with one article (a);
      // pulling it down asks the site a second time, and its new list
      // (a, b) shows. Pulling down on the error asks again too.
      // Result: as expected, first run (1 Jan 2027).
      phone(w);
      final site = FakeSite([
        ok(feedOf([entry('a')])),
        ok(feedOf([entry('a'), entry('b')])),
      ]);
      await w.pumpWidget(page(site));
      await settle(w);
      expect(find.text('عنوان b'), findsNothing);
      await w.fling(find.byType(Scrollable).first, const Offset(0, 400), 1500);
      await settle(w, 1500);
      expect(site.requests, 2);
      expect(find.text('عنوان b'), findsOneWidget);
      await endTest(w);

      final down = FakeSite([status(500)]);
      await w.pumpWidget(page(down));
      await settle(w);
      await w.fling(find.byType(Scrollable).first, const Offset(0, 400), 1500);
      await settle(w, 1500);
      expect(down.requests, 2);
      await endTest(w);
    });
  });

  group('A11 the row on both home screens', () {
    ListView listOf(WidgetTester w, Type screen) => w.widget<ListView>(find
        .descendant(of: find.byType(screen), matching: find.byType(ListView))
        .first);

    Widget lastChild(ListView list) =>
        (list.childrenDelegate as SliverChildListDelegate).children.last;

    testWidgets("the patient's home: last, and the page has the SOS bar", (w) async {
      // Expected (before the first run): the last child of the patient's
      // home list is the health articles row ("مقالات صحية", "توعية عن
      // صحة القلب من موقع منجي"); a tap opens ArticlesScreen with one SOS
      // bar under it (the home tab itself has none: it is the shell's).
      // Result: as expected, first run (1 Jan 2027).
      phone(w);
      final db = FakeFirebaseFirestore();
      final auth = FakeAuth(patientA);
      await w.pumpWidget(app(PatientSide(
        isArabic: true,
        child: HomeScreen(
          isArabic: true,
          fullName: 'Test Patient',
          onOpenCapture: () {},
          uid: patientA,
          history: FakeHistory(db, auth: auth),
          events: FakeEvents({}),
          articles: service(FakeSite([ok(realFeed())])),
        ),
      )));
      await settle(w);
      expect(lastChild(listOf(w, HomeScreen)), isA<HealthArticlesRow>());
      expect(find.byType(SosBar), findsNothing);
      await w.scrollUntilVisible(find.text(ar.rowTitle), 200,
          scrollable: find.byType(Scrollable).first);
      expect(find.text(ar.rowSub), findsOneWidget);
      await w.tap(find.text(ar.rowTitle));
      await settle(w);
      expect(find.byType(ArticlesScreen), findsOneWidget);
      expect(find.byType(SosBar), findsOneWidget);
      await endTest(w);
    });

    testWidgets("the caregiver's home: last, under the patient cards, no SOS bar", (w) async {
      // Expected (before the first run): with one patient, and with none,
      // the last child of the caregiver's home list is the health articles
      // row (under the patient's card); a tap opens ArticlesScreen with no
      // SOS bar.
      // Result: as expected, first run (1 Jan 2027).
      phone(w);
      for (final links in [
        [link(patientA, 'Test Patient')],
        <Never>[],
      ]) {
        final db = FakeFirebaseFirestore();
        await w.pumpWidget(app(CaregiverHomeScreen(
          isArabic: true,
          links: FakeLinks(links),
          uid: caregiverC,
          account: AccountService(auth: FakeAuth(caregiverC), db: db),
          db: db,
          articles: service(FakeSite([ok(realFeed())])),
        )));
        await settle(w);
        expect(lastChild(listOf(w, CaregiverHomeScreen)), isA<HealthArticlesRow>(),
            reason: '${links.length} patient(s)');
        await w.scrollUntilVisible(find.text(ar.rowTitle), 200,
            scrollable: find.byType(Scrollable).first);
        if (links.isNotEmpty) {
          expect(w.getTopLeft(find.text(ar.rowTitle)).dy,
              greaterThan(w.getTopLeft(find.text('Test Patient')).dy));
        }
        await w.tap(find.text(ar.rowTitle));
        await settle(w);
        expect(find.byType(ArticlesScreen), findsOneWidget);
        expect(find.byType(SosBar), findsNothing);
        await endTest(w);
      }
    });
  });

  testWidgets('A12 360x740, text 1.0 and 1.3, Arabic and English: no overflow', (w) async {
    // Expected (before the first run): in each language and text size, the
    // list (scrolled to its end), the stale list, the error, no articles
    // and the loading state all lay out with no overflow or other error;
    // so does the home row alone.
    // Result: first run (1 Jan 2027): no overflow in any case; the test then
    // failed on its own "loading" case: the site never answered, so the
    // service's 10 s timeout timer was still pending when the case ended.
    // Each case now runs past the timeout (loading then shows the error,
    // checked too) before the next; the checks are the same. Second
    // run: as expected.
    phone(w);
    for (final arabic in [true, false]) {
      for (final scale in [1.0, 1.3]) {
        final where = '${arabic ? 'ar' : 'en'} x$scale';
        final states = <String, FakeSite Function()>{
          'list': () => FakeSite([ok(realFeed())]),
          'stale': () {
            store.saved = SavedArticles(realFeed(), DateTime(2026, 12, 31));
            return FakeSite([status(500)]);
          },
          'error': () => FakeSite([status(500)]),
          'empty': () => FakeSite([ok(feedOf([]))]),
          'loading': () => FakeSite([Completer<FetchReply>()]),
        };
        for (final s in states.entries) {
          store = MemoryStore();
          await w.pumpWidget(page(s.value(), arabic: arabic, scale: scale));
          await settle(w);
          for (var i = 0; i < 12; i++) {
            await w.drag(find.byType(Scrollable).first, const Offset(0, -500));
            await w.pump();
          }
          expect(w.takeException(), isNull, reason: '$where ${s.key}');
          // past the 10 s timeout: "loading" turns into the error, which
          // must lay out too, and no timer is left for the next state
          await w.pump(const Duration(seconds: 11));
          await w.pump();
          expect(w.takeException(), isNull, reason: '$where ${s.key}, later');
          await endTest(w);
        }
        await w.pumpWidget(app(
          Builder(
            builder: (c) => MediaQuery(
              data: MediaQuery.of(c).copyWith(textScaler: TextScaler.linear(scale)),
              child: Scaffold(body: HealthArticlesRow(isArabic: arabic)),
            ),
          ),
          ar: arabic,
        ));
        await w.pump();
        expect(w.takeException(), isNull, reason: '$where row');
        await endTest(w);
      }
    }
  });

  testWidgets('A13 two quick taps on a card: one opening', (w) async {
    // Expected (before the first run): two quick taps on a card call the
    // opener once; so do two taps while the first opening has not
    // answered yet.
    // Result: as expected, first run (1 Jan 2027).
    phone(w);
    final opener = FakeOpener([true]);
    await w.pumpWidget(page(FakeSite([ok(realFeed())]), opener: opener));
    await settle(w);
    await w.tap(card(realTitles.first));
    await w.tap(card(realTitles.first));
    await w.pump();
    expect(opener.calls, hasLength(1));
    await endTest(w);

    final slow = Completer<bool>();
    var calls = 0;
    await w.pumpWidget(app(ArticlesScreen(
      isArabic: true,
      service: service(FakeSite([ok(realFeed())])),
      opener: (url, mode) {
        calls++;
        return slow.future;
      },
    )));
    await settle(w);
    await w.tap(card(realTitles.first));
    await w.pump(const Duration(milliseconds: 100));
    await w.tap(card(realTitles.first));
    await w.pump();
    expect(calls, 1);
    slow.complete(true);
    await settle(w);
    expect(calls, 1);
    await endTest(w);
  });
}
