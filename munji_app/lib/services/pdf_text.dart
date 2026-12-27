import 'package:pdf/widgets.dart' as pw;

import 'pdf_fonts.dart';

/// The direction of text a person typed (a patient's name, a note), for the
/// PDFs: the direction of its first strong letter, whatever the page's
/// language. An Arabic (or Hebrew) letter is right to left, a Latin, Greek
/// or Cyrillic letter is left to right; digits, spaces, punctuation and
/// Arabic marks are not strong. Null when there is no strong letter: the
/// text keeps the page's direction.
///
/// The pdf package shapes and orders Arabic only inside right-to-left text,
/// so an Arabic name on an English page must be drawn right to left, or it
/// reads backwards.
pw.TextDirection? typedTextDirection(String text) {
  for (final c in text.runes) {
    if (_rtl(c)) return pw.TextDirection.rtl;
    if (_ltr(c)) return pw.TextDirection.ltr;
  }
  return null;
}

/// Text a person typed, as the PDFs draw it: in its own direction
/// ([typedTextDirection]), and, when that is right to left, with the Arabic
/// word spacing (PdfFonts.arabicWordSpacing) even on an English page.
pw.Text typedText(String text, pw.TextStyle style, {pw.TextAlign? textAlign}) {
  final dir = typedTextDirection(text);
  return pw.Text(
    text,
    style: dir == pw.TextDirection.rtl ? style.copyWith(wordSpacing: PdfFonts.arabicWordSpacing) : style,
    textDirection: dir,
    textAlign: textAlign,
  );
}

bool _rtl(int c) =>
    (c >= 0x05D0 && c <= 0x05F2) || // Hebrew letters
    (c >= 0x0620 && c <= 0x064A) || // Arabic letters
    (c >= 0x066E && c <= 0x066F) ||
    (c >= 0x0671 && c <= 0x06D3) ||
    c == 0x06D5 ||
    (c >= 0x06FA && c <= 0x06FF) ||
    (c >= 0x0750 && c <= 0x077F) || // Arabic Supplement
    (c >= 0x08A0 && c <= 0x08C9) || // Arabic Extended-A
    (c >= 0xFB1D && c <= 0xFDFF) || // Hebrew and Arabic presentation forms
    (c >= 0xFE70 && c <= 0xFEFC);

bool _ltr(int c) =>
    (c >= 0x41 && c <= 0x5A) ||
    (c >= 0x61 && c <= 0x7A) ||
    (c >= 0xC0 && c <= 0x24F && c != 0xD7 && c != 0xF7) || // Latin-1 and Extended letters
    (c >= 0x0370 && c <= 0x03FF) || // Greek
    (c >= 0x0400 && c <= 0x04FF); // Cyrillic
