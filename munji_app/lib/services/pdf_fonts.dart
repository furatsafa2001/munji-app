import 'package:flutter/services.dart' show rootBundle;
import 'package:pdf/widgets.dart' as pw;

/// The fonts of every PDF the app makes (the recording, the period report,
/// and the next ones), Arabic and English alike.
///
/// IBM Plex Sans Arabic, static Regular and Bold, OFL-1.1
/// (assets/fonts/IBMPlexSansArabic-OFL.txt). It has every Arabic
/// Presentation Forms-B letter and Latin. Not Tajawal, which stays for the
/// screen: the pdf package shapes Arabic itself, drawing each letter as its
/// Presentation Forms-B glyph, and Tajawal has no isolated yeh (U+FEF1), so
/// the final yeh after dal, as in حمدي, vanished.
class PdfFonts {
  static const regularAsset = 'assets/fonts/IBMPlexSansArabic-Regular.ttf';
  static const boldAsset = 'assets/fonts/IBMPlexSansArabic-Bold.ttf';

  /// The space between words of Arabic text, as a multiple of the font's
  /// space (the pdf package's default is 1). The tail of a final reh or
  /// zain reaches into the space after it, and at 1 two words can look like
  /// one (تقرير متابعة read as تقريرمتابعة in the report's bold title).
  static const double arabicWordSpacing = 1.5;

  /// The document theme: Regular as the base font, Bold as the bold one.
  /// On an Arabic page every text takes [arabicWordSpacing].
  static Future<pw.ThemeData> theme({bool arabic = false}) async {
    final t = pw.ThemeData.withFont(
      base: pw.Font.ttf(await rootBundle.load(regularAsset)),
      bold: pw.Font.ttf(await rootBundle.load(boldAsset)),
    );
    return arabic
        ? t.copyWith(defaultTextStyle: t.defaultTextStyle.copyWith(wordSpacing: arabicWordSpacing))
        : t;
  }
}
