// Task P2, part 2: text a person typed (the patient's name) takes its
// direction from its own first strong letter, not from the page's language.
// The pdf package orders an Arabic run only inside right-to-left text, so an
// Arabic name in the English PDFs was drawn backwards (يزوف يدمح).
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/services/ecg_capture.dart';
import 'package:munji_app/services/history_data.dart';
import 'package:munji_app/services/pdf_fonts.dart';
import 'package:munji_app/services/pdf_text.dart';
import 'package:munji_app/services/recording_pdf.dart';
import 'package:munji_app/services/report_pdf.dart';
import 'package:pdf/widgets.dart' as pw;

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

final _data = EcgRecordingData(
    startedAt: DateTime.utc(2026, 12, 25, 11, 30), sampleRateHz: 250, uvPerLsb: 1.0, samples: Int16List(7500));

/// The patient's value widget on the recording's info line, as the PDF
/// builds it.
pw.Widget _recordingName(String name, {required bool arabic}) {
  final fields = RecordingPdf.headerFields(recording: _recording, data: _data, patientName: name, arabic: arabic);
  final row = (RecordingPdf.infoLine(fields) as pw.Wrap).children.first as pw.Row;
  final parts = row.children.where((w) => w is! pw.SizedBox).toList();
  return parts.last;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('D1 the direction comes from the first strong letter', () {
    // Expected (before the first run): 'حمدي فوزي' rtl; 'Ahmed Ali' ltr;
    // 'Ahmed أحمد' ltr (the first strong letter is Latin); 'أحمد Ahmed'
    // rtl. With no strong letter ('-', '123', '') null: the text keeps the
    // page's direction.
    // Result (27 Dec 2026): as expected, first run. Passed.
    expect(typedTextDirection('حمدي فوزي'), pw.TextDirection.rtl);
    expect(typedTextDirection('Ahmed Ali'), pw.TextDirection.ltr);
    expect(typedTextDirection('Ahmed أحمد'), pw.TextDirection.ltr);
    expect(typedTextDirection('أحمد Ahmed'), pw.TextDirection.rtl);
    expect(typedTextDirection('-'), isNull);
    expect(typedTextDirection('123'), isNull);
    expect(typedTextDirection(''), isNull);
  });

  test('D2 the recording PDF draws the name in its own direction', () {
    // Expected (before the first run): on the English page, 'حمدي فوزي' is
    // a Text (RichText) whose textDirection is rtl; on the Arabic page,
    // 'Ahmed Ali' is a Text whose textDirection is ltr; 'حمدي فوزي' on the
    // Arabic page is rtl. Its text is the name, unchanged.
    // Result (27 Dec 2026): as expected, first run. Passed.
    for (final (name, arabic, dir) in [
      ('حمدي فوزي', false, pw.TextDirection.rtl),
      ('Ahmed Ali', true, pw.TextDirection.ltr),
      ('حمدي فوزي', true, pw.TextDirection.rtl),
    ]) {
      final w = _recordingName(name, arabic: arabic);
      expect(w, isA<pw.RichText>(), reason: name);
      final t = w as pw.RichText;
      expect(t.textDirection, dir, reason: '$name, ${arabic ? 'ar' : 'en'}');
      expect((t.text as pw.TextSpan).text, name);
    }
  });

  test('D3 the report draws the name in its own direction, on the page side', () {
    // Expected (before the first run): in the English report 'حمدي فوزي' is
    // a Text with textDirection rtl and textAlign left (the value stays at
    // the start of an English row); in the Arabic report 'Ahmed Ali' is ltr
    // with textAlign right.
    // Result (27 Dec 2026): as expected, first run. Passed.
    final en = ReportPdf.patientValue('حمدي فوزي', arabic: false);
    expect(en.textDirection, pw.TextDirection.rtl);
    expect(en.textAlign, pw.TextAlign.left);
    final ar = ReportPdf.patientValue('Ahmed Ali', arabic: true);
    expect(ar.textDirection, pw.TextDirection.ltr);
    expect(ar.textAlign, pw.TextAlign.right);
  });

  test('D4 Arabic word spacing: Arabic pages and right-to-left typed text', () async {
    // Expected (before the first run): PdfFonts.arabicWordSpacing is 1.5;
    // the Arabic theme's default style has wordSpacing 1.5, the English
    // theme's 1 (the pdf package's default); on the English recording page
    // the name 'حمدي فوزي' has wordSpacing 1.5, and 'Ahmed Ali' there keeps
    // the style's own (null: the page's, 1); the English report's
    // 'حمدي فوزي' has 1.5.
    // Result (27 Dec 2026): the first run stopped before any check, on a
    // setup error in this file (the test binding was not initialized, and
    // PdfFonts.theme loads the fonts with rootBundle). Added
    // TestWidgetsFlutterBinding.ensureInitialized() to main; no check
    // changed. Second run: as expected. Passed.
    expect(PdfFonts.arabicWordSpacing, 1.5);
    expect((await PdfFonts.theme(arabic: true)).defaultTextStyle.wordSpacing, 1.5);
    expect((await PdfFonts.theme()).defaultTextStyle.wordSpacing, 1);
    pw.TextStyle? styleOf(pw.Widget w) => ((w as pw.RichText).text as pw.TextSpan).style;
    expect(styleOf(_recordingName('حمدي فوزي', arabic: false))!.wordSpacing, 1.5);
    expect(styleOf(_recordingName('Ahmed Ali', arabic: false))!.wordSpacing, isNull);
    expect(styleOf(ReportPdf.patientValue('حمدي فوزي', arabic: false))!.wordSpacing, 1.5);
  });
}
