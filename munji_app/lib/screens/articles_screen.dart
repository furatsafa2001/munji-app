import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../l10n/article_strings.dart';
import '../services/articles_service.dart';
import '../theme/munji_theme.dart';
import '../widgets/munji_widgets.dart';
import '../widgets/open_screen.dart';
import '../widgets/vitals.dart';

/// Opens [url] in [mode]: true when it opened.
typedef ArticleOpener = Future<bool> Function(Uri url, LaunchMode mode);

Future<bool> _launch(Uri url, LaunchMode mode) => launchUrl(url, mode: mode);

/// "Health articles": the last row of both home screens. Opened with
/// [openScreen], so on the patient's side the page has the SOS bar under
/// it, as every other page does.
class HealthArticlesRow extends StatelessWidget {
  const HealthArticlesRow({super.key, required this.isArabic, this.service, this.opener});

  final bool isArabic;

  /// For tests; the app's own when null.
  final ArticlesService? service;
  final ArticleOpener? opener;

  @override
  Widget build(BuildContext context) {
    final t = ArticleStrings(isArabic);
    return MunjiRow(
      icon: Icons.article_outlined,
      title: t.rowTitle,
      subtitle: t.rowSub,
      onTap: () => openScreen<void>(
        context,
        (_) => ArticlesScreen(isArabic: isArabic, service: service, opener: opener),
      ),
    );
  }
}

/// The articles from the Munji website, a card each, in the site's order.
/// A card opens the article's page on the site in the in-app browser, so
/// its sources and its "for awareness" note show as the site wrote them.
///
/// The cards are Arabic, as the articles are, whatever the app's language;
/// in English a line says so.
class ArticlesScreen extends StatefulWidget {
  ArticlesScreen({
    super.key,
    required this.isArabic,
    ArticlesService? service,
    ArticleOpener? opener,
  })  : service = service ?? ArticlesService(),
        opener = opener ?? _launch;

  final bool isArabic;
  final ArticlesService service;
  final ArticleOpener opener;

  @override
  State<ArticlesScreen> createState() => _ArticlesScreenState();
}

class _ArticlesScreenState extends State<ArticlesScreen> {
  /// What is shown: the saved copy at first, then the site's.
  ArticlesFeed? _feed;

  /// Nothing to show, and the site could not be reached.
  bool _failed = false;

  /// An article is opening, or opened less than [_openGap] ago: a second
  /// tap then is the same tap (a quick double tap opens one page).
  bool _opening = false;
  DateTime? _openedAt;
  static const _openGap = Duration(seconds: 1);

  ArticleStrings get t => ArticleStrings(widget.isArabic);

  @override
  void initState() {
    super.initState();
    _start();
  }

  Future<void> _start() async {
    final saved = await widget.service.cached();
    if (!mounted) return;
    if (saved != null) setState(() => _feed = saved);
    await _refresh();
  }

  Future<void> _refresh() async {
    if (_feed == null && _failed) setState(() => _failed = false);
    try {
      final feed = await widget.service.refresh();
      if (mounted) setState(() => _feed = feed);
    } on ArticlesError {
      if (mounted) setState(() => _failed = _feed == null);
    }
  }

  Future<void> _open(Article article) async {
    final now = DateTime.now();
    final last = _openedAt;
    if (_opening || (last != null && now.difference(last) < _openGap)) return;
    if (!isMunjiPage(article.url)) return;
    _opening = true;
    _openedAt = now;
    try {
      if (await _try(article.url, LaunchMode.inAppBrowserView)) return;
      if (await _try(article.url, LaunchMode.externalApplication)) return;
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(t.openFailed)));
    } finally {
      _opening = false;
    }
  }

  Future<bool> _try(Uri url, LaunchMode mode) async {
    try {
      return await widget.opener(url, mode);
    } catch (e) {
      debugPrint('articles: open failed (${e.runtimeType})');
      return false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final feed = _feed;
    return Scaffold(
      backgroundColor: MunjiColors.bg,
      body: SafeArea(
        child: RefreshIndicator(
          onRefresh: _refresh,
          child: ListView(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.fromLTRB(
                MunjiSpace.lg, MunjiSpace.md, MunjiSpace.lg, MunjiSpace.xxl),
            children: [
              DetailHeader(title: t.title),
              const SizedBox(height: MunjiSpace.sm),
              Text(t.intro, style: MunjiText.body.copyWith(color: MunjiColors.slate)),
              if (!widget.isArabic) ...[
                const SizedBox(height: MunjiSpace.xs),
                Text(t.inArabic, style: MunjiText.small),
              ],
              const SizedBox(height: MunjiSpace.lg),
              if (feed == null && _failed) ..._error()
              else if (feed == null)
                const Padding(
                  padding: EdgeInsets.only(top: 60),
                  child: Center(child: CircularProgressIndicator()),
                )
              else ...[
                if (feed.stale) ...[
                  _StaleNote(text: t.stale),
                  const SizedBox(height: MunjiSpace.md),
                ],
                if (feed.articles.isEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 40),
                    child: Text(t.empty,
                        textAlign: TextAlign.center,
                        style: MunjiText.body.copyWith(color: MunjiColors.slate)),
                  )
                else
                  for (final article in feed.articles) ...[
                    ArticleCard(article: article, onTap: () => _open(article)),
                    const SizedBox(height: MunjiSpace.md),
                  ],
              ],
            ],
          ),
        ),
      ),
    );
  }

  List<Widget> _error() => [
        MunjiError(t.loadFailed),
        const SizedBox(height: MunjiSpace.md),
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: OutlinedButton.icon(
            onPressed: _refresh,
            icon: const Icon(Icons.refresh_rounded, size: 18),
            label: Text(t.retry),
          ),
        ),
      ];
}

class _StaleNote extends StatelessWidget {
  const _StaleNote({required this.text});
  final String text;

  @override
  Widget build(BuildContext context) => Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Icon(Icons.cloud_off_outlined, size: 16, color: MunjiColors.muted),
          const SizedBox(width: MunjiSpace.sm),
          Expanded(child: Text(text, style: MunjiText.small)),
        ],
      );
}

/// One article: its picture, category, title, summary and reading time.
/// Arabic and right to left, in the app's Arabic font, in either language.
class ArticleCard extends StatelessWidget {
  const ArticleCard({super.key, required this.article, required this.onTap});

  final Article article;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final time = readingTimeAr(article.readingMinutes);
    return Directionality(
      textDirection: TextDirection.rtl,
      child: DefaultTextStyle.merge(
        style: const TextStyle(fontFamily: 'Tajawal'),
        child: Semantics(
          button: true,
          label: time == null ? article.title : '${article.title}، $time',
          excludeSemantics: true,
          child: MunjiCard(
            onTap: onTap,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                ClipRRect(
                  borderRadius: BorderRadius.circular(MunjiRadius.r2),
                  child: AspectRatio(aspectRatio: _ratio, child: _image()),
                ),
                const SizedBox(height: MunjiSpace.md),
                if (article.category.isNotEmpty) ...[
                  Text(article.category, style: MunjiText.small),
                  const SizedBox(height: MunjiSpace.xs),
                ],
                Text(article.title,
                    style: MunjiText.h3,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis),
                if (article.summary.isNotEmpty) ...[
                  const SizedBox(height: MunjiSpace.xs),
                  Text(article.summary,
                      style: MunjiText.body.copyWith(
                          color: MunjiColors.slate, fontWeight: FontWeight.w500),
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis),
                ],
                if (time != null) ...[
                  const SizedBox(height: MunjiSpace.sm),
                  Row(
                    children: [
                      const Icon(Icons.schedule_rounded, size: 14, color: MunjiColors.muted),
                      const SizedBox(width: MunjiSpace.xs),
                      Flexible(child: Text(time, style: MunjiText.small)),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// The picture's own shape, or 16:9; kept between 3:4 and 3:1 so an odd
  /// size from the feed cannot make a card very tall or a sliver.
  double get _ratio {
    final w = article.imageWidth, h = article.imageHeight;
    if (w == null || h == null) return 16 / 9;
    return (w / h).clamp(0.75, 3.0);
  }

  Widget _image() {
    final url = article.image;
    if (url == null) return const _ImagePlaceholder();
    return Image.network(
      url.toString(),
      fit: BoxFit.cover,
      excludeFromSemantics: true,
      frameBuilder: (context, child, frame, sync) =>
          frame == null && !sync ? const _ImagePlaceholder() : child,
      errorBuilder: (context, error, stack) => const _ImagePlaceholder(),
    );
  }
}

/// Before the picture has loaded, when it cannot, and offline.
class _ImagePlaceholder extends StatelessWidget {
  const _ImagePlaceholder();

  @override
  Widget build(BuildContext context) => const ColoredBox(
        color: MunjiColors.blue50,
        child: Center(
          child: Icon(Icons.favorite_border_rounded, size: 32, color: MunjiColors.blue),
        ),
      );
}
