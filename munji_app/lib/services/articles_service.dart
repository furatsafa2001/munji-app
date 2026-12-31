import 'dart:async';
import 'dart:convert';
import 'dart:io' hide BytesBuilder;
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The health articles, from the Munji website: https://munji.co/articles.json
/// (Arabic only). The app shows a card for each and opens the article's own
/// page on the site, where its sources, its date and its "for awareness"
/// note are, as the site wrote them; the app never shows an article's text.
///
/// The last list that loaded is kept on the phone and shown when the site
/// cannot be reached. The pictures are not kept (that would need a cache
/// package): offline, the cards show their placeholder.
final articlesUri = Uri.parse('https://munji.co/articles.json');

const articlesTimeout = Duration(seconds: 10);

/// A bigger answer is not the feed.
const maxFeedBytes = 1024 * 1024;

/// At most this many articles are shown.
const maxArticles = 50;

/// Only https pages on the Munji site open, and only its pictures load.
bool isMunjiPage(Uri? uri) =>
    uri != null &&
    uri.scheme == 'https' &&
    (uri.host == 'munji.co' || uri.host == 'www.munji.co') &&
    (!uri.hasPort || uri.port == 443);

class Article {
  const Article({
    required this.id,
    required this.title,
    required this.summary,
    required this.category,
    required this.url,
    this.image,
    this.imageWidth,
    this.imageHeight,
    this.readingMinutes,
  });

  final String id;
  final String title;
  final String summary;
  final String category;

  /// The article's page on the site.
  final Uri url;

  /// Null when the feed gives none, or one off the site.
  final Uri? image;
  final double? imageWidth;
  final double? imageHeight;

  /// 1 to 120, or null.
  final int? readingMinutes;

  /// Null for an entry that cannot be shown: no id, no title, or a page
  /// that is not an https page on the site.
  static Article? fromJson(Object? json) {
    if (json is! Map<String, dynamic>) return null;
    final id = json['id'];
    final title = json['title'];
    if (id is! String || id.trim().isEmpty) return null;
    if (title is! String || title.trim().isEmpty) return null;
    final url = _uri(json['url']);
    if (!isMunjiPage(url)) return null;
    final image = _uri(json['image']);
    final minutes = json['reading_minutes'];
    return Article(
      id: id,
      title: title.trim(),
      summary: _text(json['summary']),
      category: _text(json['category']),
      url: url!,
      image: isMunjiPage(image) ? image : null,
      imageWidth: _positive(json['image_width']),
      imageHeight: _positive(json['image_height']),
      readingMinutes:
          minutes is int && minutes >= 1 && minutes <= 120 ? minutes : null,
    );
  }

  static Uri? _uri(Object? v) => v is String ? Uri.tryParse(v.trim()) : null;
  static String _text(Object? v) => v is String ? v.trim() : '';
  static double? _positive(Object? v) =>
      v is num && v > 0 && v.isFinite ? v.toDouble() : null;
}

/// The articles of [raw], in the feed's order: the first [maxArticles] that
/// can be shown. Throws a [FormatException] when [raw] is not the feed (not
/// JSON, not an object, or its "articles" is not a list).
List<Article> parseArticles(String raw) {
  final json = jsonDecode(raw);
  if (json is! Map<String, dynamic>) {
    throw const FormatException('the feed is not an object');
  }
  final list = json['articles'];
  if (list is! List) throw const FormatException('articles is not a list');
  final articles = <Article>[];
  for (final entry in list) {
    final article = Article.fromJson(entry);
    if (article == null) continue;
    articles.add(article);
    if (articles.length == maxArticles) break;
  }
  return articles;
}

class ArticlesFeed {
  const ArticlesFeed(this.articles, {required this.fetchedAt, this.stale = false});

  final List<Article> articles;

  /// When this list was loaded from the site.
  final DateTime fetchedAt;

  /// The saved copy, shown because the site could not be reached now.
  final bool stale;
}

/// The list could not be loaded, and none is saved. [kind] is what went
/// wrong ("status 404", "TimeoutException"), never an address or a text.
class ArticlesError implements Exception {
  const ArticlesError(this.kind);
  final String kind;

  @override
  String toString() => 'ArticlesError($kind)';
}

/// The site's answer: its status and body.
class FetchReply {
  const FetchReply(this.status, this.body);
  final int status;
  final List<int> body;
}

typedef ArticlesFetch = Future<FetchReply> Function(Uri uri);

/// GET [uri] with dart:io: no cached answer, at most [timeout] in all, and
/// no more than [maxFeedBytes] read.
Future<FetchReply> httpFetch(Uri uri, {Duration timeout = articlesTimeout}) async {
  final client = HttpClient()..connectionTimeout = timeout;
  try {
    return await _get(client, uri).timeout(timeout);
  } finally {
    client.close(force: true);
  }
}

Future<FetchReply> _get(HttpClient client, Uri uri) async {
  final request = await client.getUrl(uri);
  request.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
  final response = await request.close();
  if (response.statusCode != HttpStatus.ok) {
    return FetchReply(response.statusCode, const []);
  }
  if (response.contentLength > maxFeedBytes) {
    throw const ArticlesError('too large');
  }
  final body = BytesBuilder(copy: false);
  await for (final chunk in response) {
    body.add(chunk);
    if (body.length > maxFeedBytes) throw const ArticlesError('too large');
  }
  return FetchReply(response.statusCode, body.takeBytes());
}

/// The last feed that loaded, as the site sent it, and when.
class SavedArticles {
  const SavedArticles(this.raw, this.at);
  final String raw;
  final DateTime at;
}

abstract class ArticlesStore {
  Future<SavedArticles?> load();
  Future<void> save(String raw, DateTime at);
}

class SharedPrefsArticlesStore implements ArticlesStore {
  static const _raw = 'articles.raw';
  static const _at = 'articles.fetchedAt';

  @override
  Future<SavedArticles?> load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_raw);
    final at = DateTime.tryParse(prefs.getString(_at) ?? '');
    if (raw == null || at == null) return null;
    return SavedArticles(raw, at);
  }

  @override
  Future<void> save(String raw, DateTime at) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_raw, raw);
    await prefs.setString(_at, at.toUtc().toIso8601String());
  }
}

class ArticlesService {
  /// [fetch], [store] and [timeout] are for tests; the app uses the defaults.
  ArticlesService({
    ArticlesFetch? fetch,
    ArticlesStore? store,
    this.timeout = articlesTimeout,
  })  : _fetch = fetch ?? httpFetch,
        _store = store ?? SharedPrefsArticlesStore();

  final ArticlesFetch _fetch;
  final ArticlesStore _store;
  final Duration timeout;

  /// The saved copy, or null when there is none (or it cannot be read).
  Future<ArticlesFeed?> cached() async {
    try {
      final saved = await _store.load();
      if (saved == null) return null;
      return ArticlesFeed(parseArticles(saved.raw), fetchedAt: saved.at);
    } catch (e) {
      debugPrint('articles: saved copy unreadable (${e.runtimeType})');
      return null;
    }
  }

  /// The list from the site, saved for next time. When the site cannot be
  /// reached, the saved copy marked stale; with none saved, an
  /// [ArticlesError]. A failed answer is never saved.
  Future<ArticlesFeed> refresh() async {
    try {
      final reply = await _fetch(articlesUri).timeout(timeout);
      if (reply.status != HttpStatus.ok) {
        throw ArticlesError('status ${reply.status}');
      }
      if (reply.body.length > maxFeedBytes) {
        throw const ArticlesError('too large');
      }
      final raw = utf8.decode(reply.body);
      final articles = parseArticles(raw);
      final at = DateTime.now();
      await _store.save(raw, at);
      return ArticlesFeed(articles, fetchedAt: at);
    } catch (e) {
      final kind = e is ArticlesError ? e.kind : '${e.runtimeType}';
      debugPrint('articles: $kind');
      final saved = await cached();
      if (saved != null) {
        return ArticlesFeed(saved.articles, fetchedAt: saved.fetchedAt, stale: true);
      }
      throw ArticlesError(kind);
    }
  }
}
