import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/l10n/article_strings.dart';
import 'package:munji_app/services/articles_service.dart';

import 'support/articles_fakes.dart';

/// A1-A7: the health articles from https://munji.co/articles.json, without
/// the site (a fake one, and a server on this machine for the real
/// HttpClient). Plain tests only: a widget test in this file would replace
/// HttpClient with Flutter's test one.
void main() {
  late MemoryStore store;
  setUp(() => store = MemoryStore());

  ArticlesService service(FakeSite site, {Duration timeout = articlesTimeout}) =>
      ArticlesService(fetch: site.call, store: store, timeout: timeout);

  test('A1 the real file: 7 articles in its order, the first as on the site', () async {
    // Expected (before the first run): the downloaded file gives 7 articles,
    // in the file's order; the first is heart-attack-warning-signs,
    // category الطوارئ القلبية, 4 minutes, its page
    // https://munji.co/articles/heart-attack-warning-signs.html and its
    // picture both on munji.co. The answer is saved, not stale.
    // Result: as expected, first run (1 Jan 2027).
    final raw = realFeed();
    final ids = [
      for (final a in (jsonDecode(raw) as Map)['articles'] as List) (a as Map)['id']
    ];
    final feed = await service(FakeSite([ok(raw)])).refresh();
    expect(feed.articles.map((a) => a.id).toList(), ids);
    expect(feed.articles, hasLength(7));
    expect(feed.stale, isFalse);
    final first = feed.articles.first;
    expect(first.id, 'heart-attack-warning-signs');
    expect(first.category, 'الطوارئ القلبية');
    expect(first.readingMinutes, 4);
    expect(first.url,
        Uri.parse('https://munji.co/articles/heart-attack-warning-signs.html'));
    expect(first.image?.host, 'munji.co');
    expect(first.image?.scheme, 'https');
    expect(first.imageWidth, 800);
    expect(first.imageHeight, 450);
    expect(store.saves, 1);
    expect(store.saved!.raw, raw);
  });

  test('A2 entries that cannot be shown are left out, the rest keep their order', () {
    // Expected (before the first run): of a, an http:// page, a page on
    // another host, one on munji.co.evil.example, one on munji.co:8443,
    // one with no title, one with an empty title, one with no id, one with
    // an empty id, then b: the list is [a, b].
    // Result: as expected, first run (1 Jan 2027).
    final list = parseArticles(feedOf([
      entry('a'),
      entry('http', change: {'url': 'http://munji.co/articles/x.html'}),
      entry('other', change: {'url': 'https://example.com/articles/x.html'}),
      entry('evil', change: {'url': 'https://munji.co.evil.example/articles/x.html'}),
      entry('port', change: {'url': 'https://munji.co:8443/articles/x.html'}),
      entry('notitle', change: {'title': null}),
      entry('emptytitle', change: {'title': '  '}),
      entry('x', change: {'id': null}),
      entry('x', change: {'id': ''}),
      entry('b'),
    ]));
    expect(list.map((a) => a.id), ['a', 'b']);
    // www.munji.co is the site too
    expect(
        parseArticles(feedOf([
          entry('www', change: {'url': 'https://www.munji.co/articles/w.html'})
        ])).single.id,
        'www');
  });

  test('A3 a picture off the site: the article stays, without it', () {
    // Expected (before the first run): an article whose picture is on
    // another host, and one whose picture is http://, are both kept, with
    // no picture; an article with a picture on www.munji.co keeps it.
    // Result: as expected, first run (1 Jan 2027).
    final list = parseArticles(feedOf([
      entry('cdn', change: {'image': 'https://cdn.example.com/a.jpg'}),
      entry('http', change: {'image': 'http://munji.co/assets/a.jpg'}),
      entry('www', change: {'image': 'https://www.munji.co/assets/a.jpg'}),
    ]));
    expect(list.map((a) => a.id), ['cdn', 'http', 'www']);
    expect(list[0].image, isNull);
    expect(list[1].image, isNull);
    expect(list[2].image, Uri.parse('https://www.munji.co/assets/a.jpg'));
  });

  test('A4 404, 500, a timeout, bad JSON, a list, more than 1 MB: an error, nothing saved', () async {
    // Expected (before the first run): each of these is an ArticlesError
    // (with no saved copy) and nothing is saved: status 404, status 500,
    // no answer within the timeout, a body that is not JSON, a top-level
    // list, "articles" that is not a list, and a body of 1 MB + 1 byte.
    // Result: as expected, first run (1 Jan 2027).
    final big = '{"articles":[]}'.padRight(maxFeedBytes + 1);
    final cases = <String, Object>{
      '404': status(404),
      '500': status(500),
      'timeout': Completer<FetchReply>(),
      'bad JSON': ok('{"articles": ['),
      'list': ok('[]'),
      'articles not a list': ok('{"articles": {}}'),
      'over 1 MB': ok(big),
    };
    for (final c in cases.entries) {
      final s = service(FakeSite([c.value]), timeout: const Duration(milliseconds: 50));
      await expectLater(s.refresh(), throwsA(isA<ArticlesError>()), reason: c.key);
      expect(store.saves, 0, reason: c.key);
    }
    expect(ArticlesService(store: store).timeout, const Duration(seconds: 10));
  });

  test('A4 the real request: no-cache, the status, and the 1 MB cap', () async {
    // Expected (before the first run): httpFetch (dart:io HttpClient) asks
    // with "Cache-Control: no-cache"; a 404 comes back as status 404; a
    // 200 body of exactly 1 MB is read; one of 1 MB + 1 byte is an
    // ArticlesError; a server that does not answer is a TimeoutException
    // after the timeout.
    // Result: as expected, first run (1 Jan 2027).
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final seen = <String?>[];
    server.listen((req) async {
      seen.add(req.headers.value(HttpHeaders.cacheControlHeader));
      switch (req.uri.path) {
        case '/404':
          req.response.statusCode = 404;
        case '/1mb':
          req.response.add(List.filled(maxFeedBytes, 32));
        case '/big':
          // no Content-Length: the cap must hold while reading
          req.response.bufferOutput = false;
          for (var i = 0; i < 9; i++) {
            req.response.add(List.filled(maxFeedBytes ~/ 8, 32));
            await req.response.flush();
          }
        case '/silent':
          await Future<void>.delayed(const Duration(seconds: 2));
      }
      await req.response.close();
    });
    Uri at(String path) => Uri.parse('http://127.0.0.1:${server.port}$path');

    expect((await httpFetch(at('/404'))).status, 404);
    expect((await httpFetch(at('/1mb'))).body.length, maxFeedBytes);
    await expectLater(httpFetch(at('/big')), throwsA(isA<ArticlesError>()));
    await expectLater(
        httpFetch(at('/silent'), timeout: const Duration(milliseconds: 200)),
        throwsA(isA<TimeoutException>()));
    expect(seen.take(3), everyElement('no-cache'));
  });

  test('A5 a success, then a failure: the saved copy, marked stale', () async {
    // Expected (before the first run): the first refresh is the site's list
    // (not stale) and is saved; the second, with the site at 500, gives
    // the same articles marked stale and saves nothing more; cached() is
    // the saved copy. With nothing saved, a failure is an ArticlesError.
    // Result: as expected, first run (1 Jan 2027).
    final site = FakeSite([ok(realFeed()), status(500)]);
    final s = service(site);
    final first = await s.refresh();
    expect(first.stale, isFalse);
    final second = await s.refresh();
    expect(second.stale, isTrue);
    expect(second.articles.map((a) => a.id), first.articles.map((a) => a.id));
    expect(store.saves, 1);
    expect((await s.cached())!.articles, hasLength(7));

    store = MemoryStore();
    await expectLater(service(FakeSite([status(500)])).refresh(),
        throwsA(isA<ArticlesError>()));
    expect(await service(FakeSite([status(500)])).cached(), isNull);
  });

  test('A6 60 articles: the first 50', () {
    // Expected (before the first run): of 60 valid articles a0..a59, the
    // list is a0..a49.
    // Result: as expected, first run (1 Jan 2027).
    final list = parseArticles(feedOf([for (var i = 0; i < 60; i++) entry('a$i')]));
    expect(list.map((a) => a.id), [for (var i = 0; i < 50; i++) 'a$i']);
  });

  test('A7 reading time: 1 to 120 minutes, in Arabic', () {
    // Expected (before the first run): missing, 0, 1, 2, 3, 10, 11, 121,
    // -1 (and "4", 4.5) read as null, null, 1, 2, 3, 10, 11, null, null
    // (null, null); shown as none, none, "دقيقة", "دقيقتان", "3 دقائق",
    // "10 دقائق", "11 دقيقة", none, none.
    // Result: as expected, first run (1 Jan 2027).
    const given = <Object?>['missing', 0, 1, 2, 3, 10, 11, 121, -1, '4', 4.5];
    final read = [
      for (final m in given)
        parseArticles(feedOf([
          m == 'missing'
              ? (entry('x')..remove('reading_minutes'))
              : entry('x', change: {'reading_minutes': m})
        ])).single.readingMinutes,
    ];
    expect(read, [null, null, 1, 2, 3, 10, 11, null, null, null, null]);
    expect(read.take(9).map(readingTimeAr).toList(), [
      null, null, 'دقيقة', 'دقيقتان', '3 دقائق', '10 دقائق', '11 دقيقة', null, null,
    ]);
  });
}
