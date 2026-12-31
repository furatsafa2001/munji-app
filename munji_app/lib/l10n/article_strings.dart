/// The health articles' words, in both languages (the articles themselves
/// are Arabic only).
class ArticleStrings {
  const ArticleStrings(this.ar);
  final bool ar;

  /// "Health", not "medical": no doctor has reviewed them.
  String get title => ar ? 'مقالات صحية' : 'Health articles';
  String get intro => ar
      ? 'مقالات توعوية من موقع منجي، ولا تغني عن استشارة الطبيب.'
      : "Awareness articles from the Munji website. They don't replace your doctor's advice.";

  /// Shown in English only: the cards stay in Arabic.
  String get inArabic => 'The articles are in Arabic.';

  String get stale => ar
      ? 'هذه آخر نسخة محفوظة، وتعذّر تحديثها الآن.'
      : "This is the last saved copy. It couldn't be updated now.";
  String get loadFailed => ar
      ? 'تعذّر تحميل المقالات. يلزم الاتصال بالإنترنت.'
      : "Couldn't load the articles. An internet connection is needed.";
  String get retry => ar ? 'إعادة المحاولة' : 'Try again';
  String get empty => ar ? 'لا توجد مقالات حاليًا.' : 'No articles right now.';
  String get openFailed => ar ? 'تعذّر فتح المقال.' : "Couldn't open the article.";

  /// The row on both home screens.
  String get rowTitle => title;
  String get rowSub => ar
      ? 'توعية عن صحة القلب من موقع منجي'
      : 'About heart health, from the Munji website';
}

/// "4 دقائق": an article's reading time, in Arabic like the article.
/// Null when the article gives none.
String? readingTimeAr(int? minutes) {
  if (minutes == null) return null;
  if (minutes == 1) return 'دقيقة';
  if (minutes == 2) return 'دقيقتان';
  if (minutes <= 10) return '$minutes دقائق';
  return '$minutes دقيقة';
}
