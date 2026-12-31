import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:munji_app/services/articles_service.dart';
import 'package:url_launcher/url_launcher.dart';

/// The site's file as downloaded on 1 Jan 2027 (updated 30 Dec 2026).
String realFeed() =>
    File('test/fixtures/articles_2026-12-30.json').readAsStringSync();

/// The saved copy, in memory.
class MemoryStore implements ArticlesStore {
  SavedArticles? saved;
  int saves = 0;

  @override
  Future<SavedArticles?> load() async => saved;

  @override
  Future<void> save(String raw, DateTime at) async {
    saves++;
    saved = SavedArticles(raw, at);
  }
}

/// The site: answers from [replies], one per request (the last again when
/// they run out). A reply is a [FetchReply], an error to throw, or a
/// [Completer] to wait on.
class FakeSite {
  FakeSite(this.replies);
  final List<Object> replies;
  int requests = 0;

  Future<FetchReply> call(Uri uri) {
    final reply = replies[requests < replies.length ? requests : replies.length - 1];
    requests++;
    if (reply is FetchReply) return Future.value(reply);
    if (reply is Completer<FetchReply>) return reply.future;
    return Future.error(reply);
  }
}

FetchReply ok(String body) => FetchReply(200, utf8.encode(body));
FetchReply status(int code) => FetchReply(code, utf8.encode('<html></html>'));

/// An entry of the feed, valid unless changed.
Map<String, Object?> entry(String id, {Map<String, Object?> change = const {}}) => {
      'id': id,
      'title': 'عنوان $id',
      'summary': 'ملخص $id',
      'category': 'نمط الحياة',
      'image': 'https://munji.co/assets/articles/$id.jpg',
      'image_width': 800,
      'image_height': 450,
      'url': 'https://munji.co/articles/$id.html',
      'published': '2026-12-30',
      'updated': '2026-12-30',
      'reading_minutes': 3,
      ...change,
    };

String feedOf(List<Map<String, Object?>> entries) => jsonEncode({
      'updated': '2026-12-30',
      'count': entries.length,
      'language': 'ar',
      'articles': entries,
    });

/// Opens nothing; answers [answers] in turn (true, false, or an error to
/// throw), and keeps each call.
class FakeOpener {
  FakeOpener([this.answers = const [true]]);
  final List<Object> answers;
  final calls = <(Uri, LaunchMode)>[];

  Future<bool> call(Uri url, LaunchMode mode) async {
    final answer = answers[calls.length < answers.length ? calls.length : answers.length - 1];
    calls.add((url, mode));
    if (answer is bool) return answer;
    throw answer;
  }
}
