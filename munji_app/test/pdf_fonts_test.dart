// Task P2: every Arabic letter right in the PDFs.
//
// The pdf package shapes Arabic itself: each letter becomes its Arabic
// Presentation Forms-B code point (isolated, initial, medial or final), and
// that glyph is drawn from the font's cmap. A code point the font lacks is
// not drawn, so a letter that stands alone (the yeh of حمدي) vanished with
// Tajawal. These tests read the fonts with the pdf package's own TtfParser.
//
// The first font tried was Noto Sans Arabic v2.013: P1 passed, P3 failed (no
// Latin letters, most ASCII punctuation missing), so it was replaced by IBM
// Plex Sans Arabic 1.1.0 and P1, P3 and P4 were run again.
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/services/ecg_capture.dart';
import 'package:munji_app/services/history_data.dart';
import 'package:munji_app/services/pdf_fonts.dart';
import 'package:munji_app/services/recording_pdf.dart';
import 'package:munji_app/services/report_data.dart';
import 'package:munji_app/services/report_pdf.dart';
import 'package:pdf/pdf.dart';

TtfParser _font(String asset) =>
    TtfParser(ByteData.sublistView(File(asset).readAsBytesSync()));

bool _has(TtfParser f, int c) => (f.charToGlyphIndexMap[c] ?? 0) > 0;

/// U+FE80 to U+FEFC: every letter of Arabic Presentation Forms-B, 125 code
/// points, all of them named.
final _formsB = [for (var c = 0xFE80; c <= 0xFEFC; c++) c];

String _hex(int c) => 'U+${c.toRadixString(16).toUpperCase().padLeft(4, '0')}';

/// Every character inside the string literals of a Dart source: comments
/// are skipped, escapes are decoded (\uXXXX, \u{X}, \n, \', ...), and the
/// code inside an interpolation is kept as it is (it is ASCII).
Set<int> _stringChars(String src) {
  final out = <int>{};
  var i = 0;
  while (i < src.length) {
    if (src.startsWith('//', i)) {
      final e = src.indexOf('\n', i);
      i = e < 0 ? src.length : e;
      continue;
    }
    if (src.startsWith('/*', i)) {
      final e = src.indexOf('*/', i);
      i = e < 0 ? src.length : e + 2;
      continue;
    }
    final ch = src[i];
    if (ch == "'" || ch == '"') {
      final raw = i > 0 && src[i - 1] == 'r';
      final triple = src.startsWith(ch * 3, i);
      final close = triple ? ch * 3 : ch;
      i += close.length;
      while (i < src.length && !src.startsWith(close, i)) {
        if (!raw && src[i] == r'\') {
          final n = src[i + 1];
          if (n == 'u') {
            if (src[i + 2] == '{') {
              final e = src.indexOf('}', i);
              out.add(int.parse(src.substring(i + 3, e), radix: 16));
              i = e + 1;
            } else {
              out.add(int.parse(src.substring(i + 2, i + 6), radix: 16));
              i += 6;
            }
            continue;
          }
          out.add(const {'n': 10, 't': 9, 'r': 13}[n] ?? n.codeUnitAt(0));
          i += 2;
          continue;
        }
        out.addAll(src[i].runes);
        i += src[i].length;
      }
      i += close.length;
      continue;
    }
    i++;
  }
  return out;
}

/// The sources whose strings the PDFs print: the two builders and the alert
/// names the recording's title takes (AlertStrings.forPatient).
const _sources = [
  'lib/services/recording_pdf.dart',
  'lib/services/report_pdf.dart',
  'lib/l10n/alert_strings.dart',
];

bool _isArabic(int c) => c >= 0x0600 && c <= 0x06FF;

const _patient = 'حمدي فوزي';

final _recording = Recording(
  id: 'p2',
  startedAt: DateTime.utc(2026, 12, 25, 11, 30),
  durationSec: 30,
  storagePath: 'p2',
  avgHr: 72,
  rmssd: 42,
  saved: false,
  kind: 'manual',
  deviceSerial: 'MUNJI-TEST',
);

/// 30 s at 250 Hz, a 2 mV spike at the start of every second (the same
/// signal as recording_pdf_test.dart's H1).
EcgRecordingData _spikes() {
  final s = Int16List(30 * 250);
  for (var k = 0; k < 30; k++) {
    for (var i = 0; i < 5; i++) {
      s[250 * k + i] = 2000;
    }
  }
  return EcgRecordingData(
      startedAt: DateTime.utc(2026, 12, 25, 11, 30), sampleRateHz: 250, uvPerLsb: 1.0, samples: s);
}

ReportSummary _week() {
  final p = ReportPeriod(DateTime.utc(2026, 12, 19), DateTime.utc(2026, 12, 25));
  return ReportSummary(p, [
    for (var i = 0; i < 7; i++)
      ReportBucket(
        start: p.first.add(Duration(days: i)),
        hrAvg: 70.0 + i,
        hrMin: 55.0 + i,
        hrMax: 110.0 + i,
        monitoredMin: 900,
        recordings: i % 3,
      ),
  ]);
}

int _pages(Uint8List bytes) =>
    RegExp(r'/Type\s*/Page[^s]').allMatches(String.fromCharCodes(bytes)).length;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('P1 the PDF fonts have every Presentation Forms-B letter', () {
    // Expected (before the first run): 125 of 125 in Regular and in Bold.
    // Result (27 Dec 2026, Noto Sans Arabic v2.013): as expected. Passed.
    // Result (27 Dec 2026, IBM Plex Sans Arabic 1.1.0): as expected. Passed.
    for (final asset in [PdfFonts.regularAsset, PdfFonts.boldAsset]) {
      final f = _font(asset);
      final missing = [for (final c in _formsB) if (!_has(f, c)) _hex(c)];
      expect(_formsB, hasLength(125));
      expect(missing, isEmpty, reason: asset);
    }
  });

  test('P2 the same check fails on Tajawal', () {
    // Expected (before the first run): 89 of 125 in Tajawal-Regular.ttf;
    // the 36 missing include U+FEF1 (yeh, isolated).
    // Result (27 Dec 2026): failed, 124 of 125. The font's own cmap has 89
    // of 125 (read directly, both Unicode subtables), but the pdf package's
    // TtfParser (3.13.1, useBidi on by default) gives each isolated form the
    // base letter's glyph when the font has none, so 35 of the 36 are
    // filled. Only U+FEF1 stays missing: the one letter that broke.
    // Expected (version 2, decided after that run): 124 of 125, the one
    // missing is U+FEF1.
    // Result (version 2): as expected. Passed.
    final f = _font('assets/fonts/Tajawal-Regular.ttf');
    final missing = [for (final c in _formsB) if (!_has(f, c)) c];
    expect(_formsB.length - missing.length, 124);
    expect(missing, [0xFEF1]);
  });

  test('P3 every character the PDFs print has a glyph', () {
    // Expected (before the first run): every character of the string
    // literals of the two builders and of AlertStrings, plus every printable
    // ASCII character (numbers, dates and units are made at run time), has
    // a glyph in Regular and in Bold. The characters that are neither ASCII
    // nor Arabic are listed in the review file.
    // Result (27 Dec 2026, Noto Sans Arabic v2.013): failed. 137
    // characters; neither ASCII nor Arabic: U+00B7, U+00D7, U+2013. Missing
    // in Noto: every Latin letter and " # $ % & ' ( ) * + / ; < = > ? @ and
    // more. The font was replaced.
    // Result (27 Dec 2026, IBM Plex Sans Arabic 1.1.0): as expected, the
    // same 137 characters, none missing in Regular or Bold. Passed.
    final chars = <int>{for (var c = 0x20; c <= 0x7E; c++) c};
    for (final s in _sources) {
      chars.addAll(_stringChars(File(s).readAsStringSync()).where((c) => c >= 0x20));
    }
    final other = [for (final c in chars) if (c > 0x7E && !_isArabic(c)) c]..sort();
    // ignore: avoid_print
    print('P3 ${chars.length} characters; neither ASCII nor Arabic: '
        '${[for (final c in other) '${_hex(c)} ${String.fromCharCode(c)}'].join(', ')}');
    for (final asset in [PdfFonts.regularAsset, PdfFonts.boldAsset]) {
      final f = _font(asset);
      final missing = [for (final c in chars) if (!_has(f, c)) '${_hex(c)} ${String.fromCharCode(c)}'];
      expect(missing, isEmpty, reason: asset);
    }
  });

  test('P4 both PDFs build with the name حمدي فوزي, in IBM Plex Sans Arabic', () async {
    // Expected (before the first run): the theme's fonts are
    // NotoSansArabic-Regular and NotoSansArabic-Bold; in Arabic and English
    // the recording PDF of a 30 s recording builds (starts %PDF) with 3
    // pages (1 standard + 2 magnified) and the report of a 7-day period
    // with 1 page.
    // Result (27 Dec 2026, Noto Sans Arabic v2.013): as expected, but the
    // run printed "Unable to find a font to draw" for the Latin letters.
    // Expected (version 2, IBM Plex Sans Arabic): the same, with the fonts
    // IBMPlexSansArabic (its PostScript name) and IBMPlexSansArabic-Bold.
    // Result (version 2): as expected, and no "Unable to find a font"
    // line. Passed.
    final theme = await PdfFonts.theme();
    expect(theme.defaultTextStyle.fontNormal!.fontName, 'IBMPlexSansArabic');
    expect(theme.defaultTextStyle.fontBold!.fontName, 'IBMPlexSansArabic-Bold');
    for (final arabic in [true, false]) {
      final rec = await RecordingPdf.build(
          recording: _recording, data: _spikes(), patientName: _patient, arabic: arabic);
      expect(String.fromCharCodes(rec.sublist(0, 4)), '%PDF');
      expect(_pages(rec), 3, reason: 'recording, ${arabic ? 'ar' : 'en'}');
      final rep = await ReportPdf.build(
          summary: _week(), patientName: _patient, arabic: arabic, generatedAt: DateTime.utc(2026, 12, 26, 9));
      expect(String.fromCharCodes(rep.sublist(0, 4)), '%PDF');
      expect(_pages(rep), 1, reason: 'report, ${arabic ? 'ar' : 'en'}');
    }
  });
}
