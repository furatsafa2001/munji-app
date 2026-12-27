import 'dart:typed_data';

import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

import '../l10n/alert_strings.dart';
import 'ai_report_data.dart';
import 'ecg_capture.dart';
import 'pdf_fonts.dart';
import 'pdf_text.dart';
import 'recording_pdf.dart';
import 'report_data.dart';

/// The period report as a PDF, in the app's language.
///
/// Always one row per day, even when the screen showed hours, so a printed
/// month fits on a page or two and a doctor can scan it. The figures are
/// the same ones the screen shows (ReportSummary), so the two never
/// disagree. Fonts are PdfFonts (IBM Plex Sans Arabic, bundled), because the
/// default PDF fonts have no Arabic.
///
/// With [ai] (task D1), the AI's rhythm analysis follows the table, as the
/// screen shows it, and its example strips follow on landscape pages, drawn
/// as the recording PDF draws a row (RecordingPdf.paperRow). [stripData]
/// holds each example strip's samples by kind, null when it could not be
/// downloaded. [aiFailed]: the analysis could not be loaded, and the section
/// says so. Without either, the PDF is as it was before.
class ReportPdf {
  static Future<Uint8List> build({
    required ReportSummary summary,
    required String patientName,
    required bool arabic,
    DateTime? generatedAt,
    AiPeriodReport? ai,
    bool aiFailed = false,
    Map<String, EcgRecordingData?> stripData = const {},
  }) async {
    final t = _T(arabic);
    final p = summary.period;
    final days = _byDay(summary);
    final now = generatedAt ?? DateTime.now();

    final doc = pw.Document(
      title: t.title,
      author: 'Munji',
      theme: await PdfFonts.theme(arabic: arabic),
    );

    const blue = PdfColor.fromInt(0xFF00537A);
    const muted = PdfColor.fromInt(0xFF6B7C8F);
    const line = PdfColor.fromInt(0xFFE3EAF1);

    pw.Widget stat(String label, String value, [String? sub]) => pw.Expanded(
          child: pw.Container(
            padding: const pw.EdgeInsets.all(10),
            margin: const pw.EdgeInsets.symmetric(horizontal: 3),
            decoration: pw.BoxDecoration(
              border: pw.Border.all(color: line),
              borderRadius: pw.BorderRadius.circular(6),
            ),
            child: pw.Column(
              crossAxisAlignment: pw.CrossAxisAlignment.start,
              children: [
                pw.Text(label, style: const pw.TextStyle(fontSize: 9, color: muted)),
                pw.SizedBox(height: 4),
                pw.Text(value, style: pw.TextStyle(fontSize: 16, fontWeight: pw.FontWeight.bold)),
                if (sub != null)
                  pw.Text(sub, style: const pw.TextStyle(fontSize: 8, color: muted)),
              ],
            ),
          ),
        );

    String n(double? v) => v == null ? '-' : v.round().toString();
    String hours(int min) => (min / 60).toStringAsFixed(1);

    doc.addPage(
      pw.MultiPage(
        pageFormat: PdfPageFormat.a4,
        margin: const pw.EdgeInsets.all(32),
        textDirection: arabic ? pw.TextDirection.rtl : pw.TextDirection.ltr,
        header: (ctx) => pw.Container(
          padding: const pw.EdgeInsets.only(bottom: 8),
          margin: const pw.EdgeInsets.only(bottom: 12),
          decoration: const pw.BoxDecoration(
            border: pw.Border(bottom: pw.BorderSide(color: blue, width: 1.5)),
          ),
          child: pw.Row(
            mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
            children: [
              pw.Text(t.title,
                  style: pw.TextStyle(fontSize: 16, fontWeight: pw.FontWeight.bold, color: blue)),
              pw.Text('Munji', style: pw.TextStyle(fontSize: 14, fontWeight: pw.FontWeight.bold, color: blue)),
            ],
          ),
        ),
        footer: (ctx) => pw.Column(
          crossAxisAlignment: pw.CrossAxisAlignment.stretch,
          children: [
            if (ai != null && !ai.isEmpty) ...[
              pw.Text(t.aiNote, style: const pw.TextStyle(fontSize: 7.5, color: muted)),
              pw.SizedBox(height: 2),
            ],
            pw.Text(t.disclaimer, style: const pw.TextStyle(fontSize: 7.5, color: muted)),
            pw.SizedBox(height: 4),
            pw.Text('${ctx.pageNumber} / ${ctx.pagesCount}',
                style: const pw.TextStyle(fontSize: 8, color: muted),
                textAlign: pw.TextAlign.center),
          ],
        ),
        build: (ctx) => [
          // who and when
          pw.Table(
            columnWidths: const {0: pw.FixedColumnWidth(90), 1: pw.FlexColumnWidth()},
            children: [
              _kv(t.patient, patientName.isEmpty ? '-' : patientName, typed: true, arabic: arabic),
              _kv(t.period, '${t.date(p.first)}  –  ${t.date(p.last)}  (${p.days} ${t.daysWord})'),
              _kv(t.generated, '${t.date(Riyadh.dateOf(now))}  ${_hm(now)}'),
            ],
          ),
          pw.SizedBox(height: 16),

          // the four numbers
          pw.Row(children: [
            stat(t.avgHr, '${n(summary.hrAvg)} bpm',
                summary.hrMin == null ? null : '${t.range}: ${n(summary.hrMin)} - ${n(summary.hrMax)}'),
            stat(t.avgHrv, summary.hrvAvg == null ? '-' : '${n(summary.hrvAvg)} ms',
                t.hrvFrom(summary.hrvCount)),
            stat(t.monitored, '${hours(summary.monitoredMin)} ${t.hoursWord}',
                '${(summary.coverage * 100).round()}% ${t.ofPeriod}'),
            stat(t.recordings, '${summary.recordings}', t.ecg30),
          ]),
          pw.SizedBox(height: 20),

          pw.Text(t.daily, style: pw.TextStyle(fontSize: 12, fontWeight: pw.FontWeight.bold)),
          pw.SizedBox(height: 8),
          pw.TableHelper.fromTextArray(
            headers: [t.colDate, t.colAvg, t.colMin, t.colMax, t.colHrv, t.colMonitored, t.colRec],
            data: [
              for (final d in days)
                [
                  t.date(d.start),
                  n(d.hrAvg),
                  n(d.hrMin),
                  n(d.hrMax),
                  n(d.hrvAvg),
                  d.monitoredMin == 0 ? '-' : hours(d.monitoredMin),
                  d.recordings == 0 ? '-' : '${d.recordings}',
                ],
            ],
            headerStyle: pw.TextStyle(fontSize: 9, fontWeight: pw.FontWeight.bold, color: PdfColors.white),
            headerDecoration: const pw.BoxDecoration(color: blue),
            cellStyle: const pw.TextStyle(fontSize: 9),
            cellAlignment: pw.Alignment.center,
            oddRowDecoration: const pw.BoxDecoration(color: PdfColor.fromInt(0xFFF5F8FB)),
            border: pw.TableBorder.all(color: line, width: 0.5),
          ),
          pw.SizedBox(height: 12),
          pw.Text(t.notes, style: const pw.TextStyle(fontSize: 8.5, color: muted)),
          if (ai != null || aiFailed) ..._aiSection(t, ai, aiFailed, arabic: arabic),
        ],
      ),
    );

    if (ai != null && ai.strips.isNotEmpty) {
      _addStripPages(doc, t, ai, stripData, arabic: arabic);
    }

    return doc.save();
  }

  static const _blue = PdfColor.fromInt(0xFF00537A);
  static const _muted = PdfColor.fromInt(0xFF6B7C8F);
  static const _line = PdfColor.fromInt(0xFFE3EAF1);

  /// Text of the Arabic PDF that may mix directions (an English term, an
  /// alert's code in brackets, a number with its unit), as pieces in
  /// reading order, as the recording PDF draws its header (PdfPiece): a run
  /// of words with an Arabic letter is drawn right to left; a run with a
  /// Latin letter or a digit and no Arabic letter is drawn in its own
  /// left-to-right widget; anything else (a dot, a dash, an Arabic comma
  /// after a time) is a piece of its own. No piece holds both directions, so
  /// the bidi algorithm never reorders a piece's parts.
  static List<PdfPiece> pieces(String text) {
    final out = <PdfPiece>[];
    final run = <String>[];
    int? runKind; // 0 right to left, 1 left to right
    void flush() {
      if (run.isNotEmpty) out.add(PdfPiece(run.join(' '), ltr: runKind == 1));
      run.clear();
      runKind = null;
    }

    for (final word in text.split(' ')) {
      if (word.isEmpty) continue;
      var w = word;
      String? tail;
      final kind = _kindOf(w);
      // a comma, semicolon or full stop after a left-to-right word is its
      // own piece, so it stays after the word in reading order
      if (kind == 1 && w.length > 1 && (w.endsWith('\u060C') || w.endsWith('\u061B') || w.endsWith('.'))) {
        tail = w.substring(w.length - 1);
        w = w.substring(0, w.length - 1);
      }
      if (kind == null) {
        flush();
        out.add(PdfPiece(w));
      } else {
        if (runKind != kind) flush();
        runKind = kind;
        run.add(w);
      }
      if (tail != null) {
        flush();
        out.add(PdfPiece(tail));
      }
    }
    flush();
    return out;
  }

  /// 0: has an Arabic letter; 1: has a Latin letter or a digit and no
  /// Arabic letter; null: neither.
  static int? _kindOf(String w) {
    if (w.runes.any((c) => c >= 0x0620 && c <= 0x06FF && !(c >= 0x0660 && c <= 0x0669))) return 0;
    if (w.runes.any((c) => (c >= 0x30 && c <= 0x39) || (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A))) {
      return 1;
    }
    return null;
  }

  /// [text] as the PDF draws it: on an Arabic page, its [pieces] side by
  /// side in reading order; on an English page, one text.
  static pw.Widget mixed(String text, pw.TextStyle style, {required bool arabic}) {
    if (!arabic) return pw.Text(text, style: style);
    final ps = pieces(text);
    if (ps.length == 1 && !ps.single.ltr) return pw.Text(text, style: style);
    return pw.Wrap(
      spacing: (style.fontSize ?? 10) * 0.28,
      runSpacing: 1,
      children: [for (final p in ps) RecordingPdf.pieceWidget(p, style)],
    );
  }

  /// The analysis section's lines, in order: what [_aiSection] draws. Pure,
  /// so the tests read the section's words and numbers.
  static List<AiPdfLine> aiLines(AiPeriodReport? r, {required bool arabic, bool failed = false}) {
    final t = _T(arabic);
    final out = [AiPdfLine(AiPdfLineKind.title, t.aiTitle)];
    AiPdfLine text(String s) => AiPdfLine(AiPdfLineKind.text, s);
    AiPdfLine sub(String s) => AiPdfLine(AiPdfLineKind.sub, s);
    if (failed || r == null) return out..add(text(t.aiLoadFailed));
    if (r.isEmpty) {
      return out
        ..add(text(t.aiEmpty))
        ..addAll([if (r.unreadable > 0) text(t.unreadable(r.unreadable))])
        ..add(AiPdfLine(AiPdfLineKind.note, t.aiNote));
    }
    AiPdfLine row(String k, String v) => AiPdfLine(AiPdfLineKind.row, k, v);
    return out
      ..addAll([
        AiPdfLine(AiPdfLineKind.strong, t.covered(r)),
        for (final w in r.inProgress) text(t.wearInProgress(w.end)),
        for (final w in r.stopped) text(t.wearError(w.end)),
        if (r.unreadable > 0) text(t.unreadable(r.unreadable)),
        AiPdfLine(AiPdfLineKind.strong, t.hoursAnalysed(r)),
        row(t.pvc, t.summed(r.pvc)),
        row(t.pvcBurden, t.burden(r.burden, r.burdenUnknown)),
        row(t.highestDay, t.burden(r.highestDay, 0)),
        row(t.peakHour, t.burden(r.peakHour, 0)),
        row(t.couplets, t.summed(r.couplets)),
        row(t.triplets, t.summed(r.triplets)),
        row(t.nsvt, t.nsvtValue(r)),
        if (r.sustainedVt > 0) row(t.sustainedVt, '${r.sustainedVt}'),
        row(t.bigeminy, t.summed(r.bigeminy)),
        row(t.trigeminy, t.summed(r.trigeminy)),
        row(t.pac, t.summed(r.pac)),
        row(t.af, t.afValue(r)),
        sub(t.alerts),
        if (r.alerts.isEmpty) text(t.noAlerts),
        for (final a in r.alerts) text(t.alertLine(a)),
        sub(t.examples),
        for (final kind in exampleKinds)
          text('${t.stripKind(kind)}: ${switch (r.stripState(kind)) {
            StripState.ready => t.stripOnPage(t.when(r.strips[kind]!.startedAt)),
            StripState.notYet => t.stripNotYet,
            StripState.none => t.stripNone,
          }}'),
        if (r.smallSignal || r.baselineWide) sub(t.signalNotes),
        if (r.smallSignal) text(t.smallSignalNote),
        if (r.baselineWide) text(t.baselineWideNote),
        AiPdfLine(AiPdfLineKind.note, t.aiNote),
      ]);
  }

  /// The analysis section, after the day table: [aiLines] drawn, the rows as
  /// one table.
  static List<pw.Widget> _aiSection(_T t, AiPeriodReport? r, bool failed, {required bool arabic}) {
    const small = pw.TextStyle(fontSize: 9);
    final headStyle = pw.TextStyle(fontSize: 9, fontWeight: pw.FontWeight.bold, color: PdfColors.white);
    final valueStyle = pw.TextStyle(fontSize: 9, fontWeight: pw.FontWeight.bold);
    pw.Widget cell(pw.Widget c, {bool head = false}) => pw.Container(
          padding: const pw.EdgeInsets.symmetric(horizontal: 6, vertical: 4),
          color: head ? _blue : null,
          child: c,
        );
    final lines = aiLines(r, arabic: arabic, failed: failed);
    final out = <pw.Widget>[pw.SizedBox(height: 20)];
    for (var i = 0; i < lines.length; i++) {
      final l = lines[i];
      switch (l.kind) {
        case AiPdfLineKind.title:
          out.addAll([
            mixed(l.text, pw.TextStyle(fontSize: 12, fontWeight: pw.FontWeight.bold, color: _blue), arabic: arabic),
            pw.SizedBox(height: 3),
          ]);
        case AiPdfLineKind.text:
        case AiPdfLineKind.strong:
          out.add(pw.Padding(
            padding: const pw.EdgeInsets.only(top: 3),
            child: mixed(l.text, l.kind == AiPdfLineKind.strong ? const pw.TextStyle(fontSize: 9.5) : small,
                arabic: arabic),
          ));
        case AiPdfLineKind.sub:
          out.add(pw.Padding(
            padding: const pw.EdgeInsets.only(top: 10, bottom: 1),
            child: mixed(l.text, pw.TextStyle(fontSize: 10.5, fontWeight: pw.FontWeight.bold), arabic: arabic),
          ));
        case AiPdfLineKind.note:
          out.addAll([
            pw.SizedBox(height: 10),
            mixed(l.text, const pw.TextStyle(fontSize: 8.5, color: _muted), arabic: arabic),
          ]);
        case AiPdfLineKind.row:
          final rows = <AiPdfLine>[];
          while (i < lines.length && lines[i].kind == AiPdfLineKind.row) {
            rows.add(lines[i++]);
          }
          i--;
          out.addAll([
            pw.SizedBox(height: 8),
            pw.Table(
              columnWidths: const {0: pw.FlexColumnWidth(3), 1: pw.FlexColumnWidth(2)},
              border: pw.TableBorder.all(color: _line, width: 0.5),
              children: [
                pw.TableRow(children: [
                  cell(pw.Text(t.colFinding, style: headStyle), head: true),
                  cell(pw.Text(t.colValue, style: headStyle), head: true),
                ]),
                for (final row in rows)
                  pw.TableRow(children: [
                    cell(mixed(row.text, small, arabic: arabic)),
                    cell(mixed(row.value!, valueStyle, arabic: arabic)),
                  ]),
              ],
            ),
          ]);
      }
    }
    return out;
  }

  /// The kinds that get a strip panel, in the report's order: those with an
  /// example strip.
  static List<String> panelKinds(AiPeriodReport r) =>
      [for (final k in exampleKinds) if (r.strips.containsKey(k)) k];

  /// The example strips on landscape pages, in the recording PDF's design
  /// (its page, margins, row height, speed and footer): one panel per kind
  /// that has a strip, its kind and wall time above its 10 s rows at
  /// 25 mm/s on 40 mm paper. A panel is never split across pages
  /// (pw.Inseparable). What the grey bands mean is said once per page,
  /// under the page's title.
  static void _addStripPages(
      pw.Document doc, _T t, AiPeriodReport r, Map<String, EcgRecordingData?> data,
      {required bool arabic}) {
    const seconds = 10.0, mmPerSec = 25.0;
    const heightMm = RecordingPdf.standardRowMm;
    const titleStyle = pw.TextStyle(fontSize: 12, fontWeight: pw.FontWeight.bold, color: _blue);
    final scaleStyle = pw.TextStyle(fontSize: 10, fontWeight: pw.FontWeight.bold, color: _blue);

    // what the grey bands of every strip mean, each once
    final bands = <(String, String)>[];
    for (final d in data.values) {
      if (d == null) continue;
      for (final b in RecordingPdf.bandParts(d, arabic: arabic)) {
        if (!bands.any((x) => x.$1 == b.$1)) bands.add(b);
      }
    }

    final panels = <pw.Widget>[];
    for (final kind in panelKinds(r)) {
      final rec = r.strips[kind]!;
      final d = data[kind];
      final title = mixed('${t.stripKind(kind)}  ${t.when(rec.startedAt)}', titleStyle, arabic: arabic);
      if (d == null) {
        panels.add(pw.Inseparable(
          child: pw.Padding(
            padding: const pw.EdgeInsets.only(bottom: 8),
            child: pw.Column(crossAxisAlignment: pw.CrossAxisAlignment.start, children: [
              title,
              pw.SizedBox(height: 4),
              pw.Text(t.stripFailed, style: const pw.TextStyle(fontSize: 9, color: _muted)),
            ]),
          ),
        ));
        continue;
      }
      final perRow = (seconds * d.sampleRateHz).round();
      final gain = EcgScale.chooseGain(data: d, perRow: perRow, rowMm: heightMm, gains: EcgScale.standardGains);
      final cut = EcgScale.cutCount(data: d, perRow: perRow, mmPerMv: gain, rowMm: heightMm);
      final scale = RecordingPdf.scaleLine(arabic: arabic, magnified: false, mmPerSec: mmPerSec, mmPerMv: gain, cut: cut);
      final rows = (d.samples.length / perRow).ceil();
      panels.add(pw.Inseparable(
        child: pw.Padding(
          padding: const pw.EdgeInsets.only(bottom: 6),
          child: pw.Column(crossAxisAlignment: pw.CrossAxisAlignment.start, children: [
            title,
            pw.SizedBox(height: 2),
            RecordingPdf.scaleLineWidget(scale, scaleStyle),
            pw.SizedBox(height: 4),
            for (var i = 0; i < rows; i++) ...[
              pw.Directionality(
                textDirection: pw.TextDirection.ltr,
                child: pw.Row(children: [
                  pw.SizedBox(
                    width: 22,
                    child: pw.Text('${(i * seconds).toStringAsFixed(0)}s',
                        style: const pw.TextStyle(fontSize: 7, color: _muted)),
                  ),
                  RecordingPdf.paperRow(
                    data: d,
                    arabic: arabic,
                    from: i * perRow,
                    to: ((i + 1) * perRow).clamp(0, d.samples.length),
                    seconds: seconds,
                    mmPerSec: mmPerSec,
                    mmPerMv: gain,
                    heightMm: heightMm,
                  ),
                ]),
              ),
              pw.SizedBox(height: 5),
            ],
          ]),
        ),
      ));
    }

    doc.addPage(pw.MultiPage(
      pageFormat: PdfPageFormat.a4.landscape,
      margin: const pw.EdgeInsets.all(20),
      textDirection: arabic ? pw.TextDirection.rtl : pw.TextDirection.ltr,
      header: (ctx) => pw.Padding(
        padding: const pw.EdgeInsets.only(bottom: 6),
        child: pw.Column(crossAxisAlignment: pw.CrossAxisAlignment.start, children: [
          pw.Row(
            mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
            children: [
              pw.Expanded(
                child: mixed('${t.aiTitle}: ${t.examples}',
                    pw.TextStyle(fontSize: 14, fontWeight: pw.FontWeight.bold, color: _blue), arabic: arabic),
              ),
              pw.Text('Munji', style: pw.TextStyle(fontSize: 13, fontWeight: pw.FontWeight.bold, color: _blue)),
            ],
          ),
          if (bands.isNotEmpty) ...[
            pw.SizedBox(height: 2),
            RecordingPdf.bandLineWidget(bands, const pw.TextStyle(fontSize: 8, color: _muted)),
          ],
        ]),
      ),
      footer: (ctx) => pw.Column(
        crossAxisAlignment: pw.CrossAxisAlignment.stretch,
        children: [
          mixed(t.stripFooter, const pw.TextStyle(fontSize: 7.5, color: _muted), arabic: arabic),
          pw.SizedBox(height: 2),
          mixed(t.aiNote, const pw.TextStyle(fontSize: 7.5, color: _muted), arabic: arabic),
          pw.Text('${ctx.pageNumber} / ${ctx.pagesCount}',
              style: const pw.TextStyle(fontSize: 8, color: _muted), textAlign: pw.TextAlign.center),
        ],
      ),
      build: (ctx) => panels,
    ));
  }

  static const _valueStyle = pw.TextStyle(fontSize: 10, fontWeight: pw.FontWeight.bold);

  /// The patient's name as the report draws it: typed by a person, so in the
  /// direction of its own first letter (typedText), and aligned to the
  /// page's start so it stays where the other values are.
  static pw.Text patientValue(String name, {required bool arabic}) =>
      typedText(name, _valueStyle, textAlign: arabic ? pw.TextAlign.right : pw.TextAlign.left);

  static pw.TableRow _kv(String k, String v, {bool typed = false, bool arabic = false}) => pw.TableRow(children: [
        pw.Padding(
          padding: const pw.EdgeInsets.symmetric(vertical: 2),
          child: pw.Text(k, style: const pw.TextStyle(fontSize: 10, color: PdfColor.fromInt(0xFF6B7C8F))),
        ),
        pw.Padding(
          padding: const pw.EdgeInsets.symmetric(vertical: 2),
          child: typed ? patientValue(v, arabic: arabic) : pw.Text(v, style: _valueStyle),
        ),
      ]);

  static String _hm(DateTime t) {
    final r = t.toUtc().add(Riyadh.offset);
    return '${r.hour.toString().padLeft(2, '0')}:${r.minute.toString().padLeft(2, '0')}';
  }

  /// Hour buckets folded into days, using the same weighting as the server.
  static List<ReportBucket> _byDay(ReportSummary s) {
    if (!s.period.hourly) return s.buckets;
    final out = <ReportBucket>[];
    for (var d = 0; d < s.period.days; d++) {
      final hours = s.buckets.skip(d * 24).take(24).toList();
      final day = ReportSummary(ReportPeriod(s.period.first, s.period.first), hours);
      out.add(ReportBucket(
        start: s.period.first.add(Duration(days: d)),
        hrAvg: day.hrAvg,
        hrMin: day.hrMin,
        hrMax: day.hrMax,
        hrvAvg: day.hrvAvg,
        hrvCount: day.hrvCount,
        monitoredMin: day.monitoredMin,
        leadOffMin: day.leadOffMin,
        recordings: day.recordings,
      ));
    }
    return out;
  }
}

class _T {
  const _T(this.ar);
  final bool ar;

  static const _monthsAr = [
    'يناير', 'فبراير', 'مارس', 'أبريل', 'مايو', 'يونيو',
    'يوليو', 'أغسطس', 'سبتمبر', 'أكتوبر', 'نوفمبر', 'ديسمبر'
  ];
  static const _monthsEn = [
    'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'
  ];

  String date(DateTime d) =>
      '${d.day} ${(ar ? _monthsAr : _monthsEn)[d.month - 1]} ${d.year}';

  String get title => ar ? 'تقرير متابعة القلب' : 'Heart monitoring report';
  String get patient => ar ? 'المريض' : 'Patient';
  String get period => ar ? 'الفترة' : 'Period';
  String get generated => ar ? 'تاريخ الإصدار' : 'Generated';
  String get daysWord => ar ? 'يوم' : 'days';
  String get hoursWord => ar ? 'ساعة' : 'h';
  String get avgHr => ar ? 'متوسط النبض' : 'Average heart rate';
  String get range => ar ? 'المدى' : 'Range';
  String get avgHrv => ar ? 'متوسط HRV' : 'Average HRV';
  String hrvFrom(int n) => ar ? 'RMSSD، $n تسجيل' : 'RMSSD, $n recordings';
  String get monitored => ar ? 'مدة المراقبة' : 'Monitored';
  String get ofPeriod => ar ? 'من الفترة' : 'of the period';
  String get recordings => ar ? 'تسجيلات ECG' : 'ECG recordings';
  String get ecg30 => ar ? '30 ثانية لكل تسجيل' : '30 seconds each';
  String get daily => ar ? 'التفاصيل اليومية' : 'Day by day';
  String get colDate => ar ? 'التاريخ' : 'Date';
  String get colAvg => ar ? 'متوسط النبض' : 'Avg HR';
  String get colMin => ar ? 'الأدنى' : 'Min';
  String get colMax => ar ? 'الأعلى' : 'Max';
  String get colHrv => 'HRV (ms)';
  String get colMonitored => ar ? 'مراقبة (ساعة)' : 'Monitored (h)';
  String get colRec => ar ? 'تسجيلات' : 'Recordings';
  String get notes => ar
      ? 'النبض بالنبضة في الدقيقة (bpm). المتوسطات موزونة بمدة المراقبة، والأدنى والأعلى من متوسط كل دقيقة. الخلايا الفارغة (-) تعني أن الجهاز لم يكن يراقب. HRV هو RMSSD من تسجيلات 30 ثانية وقت الراحة (قياس قصير)، بعد استبعاد النبضات المبكرة، وليس من القراءة المستمرة.'
      : 'Heart rate in beats per minute. Averages are weighted by monitored time; min and max are one-minute averages. A dash means the patch was not monitoring. HRV is RMSSD from 30-second resting recordings (short-term), with premature beats left out, not from the continuous reading.';
  String get disclaimer => ar
      ? 'هذا التقرير من جهاز منجي للمتابعة المنزلية، وليس تشخيصًا طبيًا ولا يغني عن رأي الطبيب.'
      : 'This report comes from the Munji home monitoring patch. It is not a medical diagnosis and does not replace a doctor\'s assessment.';

  // the AI's rhythm analysis (D1), the same words as the screen's. Medical
  // terms stay in English, with a short Arabic word beside each in Arabic.

  String hm(DateTime t) {
    final r = t.toUtc().add(Riyadh.offset);
    return '${r.hour.toString().padLeft(2, '0')}:${r.minute.toString().padLeft(2, '0')}';
  }

  /// A wall time in Riyadh: '20 ديسمبر 08:00'.
  String when(DateTime t) {
    final d = Riyadh.dateOf(t);
    return '${d.day} ${(ar ? _monthsAr : _monthsEn)[d.month - 1]} ${hm(t)}';
  }

  String get aiTitle => ar ? 'تحليل النظم الآلي' : 'Automated rhythm analysis';
  String get aiEmpty => ar ? 'ما فيه تحليل في هذي الفترة' : 'No analysis in this period';
  String get aiLoadFailed => ar ? 'تعذّر تحميل التحليل.' : 'Could not load the analysis.';
  String get aiNote => ar
      ? 'هذا التحليل آلي ولم يراجعه فني تخطيط قلب. للمراقبة فقط، وليس تشخيصًا.'
      : 'Automated analysis, not reviewed by an ECG technician. For monitoring only, not a diagnosis.';
  String get colFinding => ar ? 'النتيجة' : 'Finding';
  String get colValue => ar ? 'القيمة' : 'Value';

  String covered(AiPeriodReport r) {
    final tail = r.lastInProgress ? (ar ? '، مستمرة' : ', in progress') : '';
    return ar
        ? 'الوقت المشمول: من ${when(r.from!)} إلى ${when(r.to!)}$tail'
        : 'Time covered: ${when(r.from!)} to ${when(r.to!)}$tail';
  }

  String wearInProgress(DateTime at) => ar
      ? 'لبسة مستمرة، التحليل لين ${when(at)}'
      : 'A wear in progress, analysed up to ${when(at)}';
  String wearError(DateTime at) => ar
      ? 'توقف التحليل بخطأ ${when(at)}، والعدّ لين هذا الوقت محسوب'
      : 'The analysis stopped with an error at ${when(at)}; its counts up to then are included';

  String unreadable(int n) {
    if (!ar) return n == 1 ? 'One wear could not be read' : '$n wears could not be read';
    if (n == 1) return 'تعذر قراءة لبسة واحدة';
    if (n == 2) return 'تعذر قراءة لبستين';
    return n <= 10 ? 'تعذر قراءة $n لبسات' : 'تعذر قراءة $n لبسة';
  }

  String _num(num v) => v == v.roundToDouble() ? '${v.round()}' : v.toStringAsFixed(1);

  String _unknown(int n) => n == 0
      ? ''
      : (ar ? ' (غير معروف في ${n == 1 ? 'لبسة واحدة' : '$n لبسات'})' : ' (not known in $n ${n == 1 ? 'wear' : 'wears'})');

  String hoursAnalysed(AiPeriodReport r) {
    final unknown = r.hoursAnalysed.unknown > r.hoursMonitored.unknown
        ? r.hoursAnalysed.unknown
        : r.hoursMonitored.unknown;
    return ar
        ? 'الساعات المحللة: ${_num(r.hoursAnalysed.value)} من ${_num(r.hoursMonitored.value)}${_unknown(unknown)}'
        : 'Hours analysed: ${_num(r.hoursAnalysed.value)} of ${_num(r.hoursMonitored.value)}${_unknown(unknown)}';
  }

  String summed(Summed s) => '${_num(s.value)}${_unknown(s.unknown)}';

  String burden(Burden? b, int unknown) {
    if (b == null) return '—${_unknown(unknown)}';
    final mark = b.mark;
    return '${b.percent}%${mark == null ? '' : '  $mark'}${_unknown(unknown)}';
  }

  String nsvtValue(AiPeriodReport r) {
    final parts = [
      summed(r.nsvt),
      if (r.nsvtLongestBeats != null) ar ? 'أطول ${r.nsvtLongestBeats} ضربات' : 'longest ${r.nsvtLongestBeats} beats',
      if (r.nsvtFastestBpm != null) ar ? 'أسرع ${_num(r.nsvtFastestBpm!.round())} bpm' : 'fastest ${_num(r.nsvtFastestBpm!.round())} bpm',
    ];
    return parts.join(' · ');
  }

  String afValue(AiPeriodReport r) {
    final pct = AiPeriodReport.percent(r.afBurden);
    final min = '${_num(r.afMinutes.value.round())} ${ar ? 'دقيقة' : 'min'}${_unknown(r.afMinutes.unknown)}';
    return '${pct == null ? '—' : '$pct%'}${_unknown(r.afUnknown)} · $min';
  }

  String get pvc => ar ? 'PVC (ضربات بطينية مبكرة)' : 'PVC';
  String get pvcBurden => ar ? 'PVC burden (نسبة الضربات البطينية)' : 'PVC burden';
  String get highestDay => ar ? 'أعلى يوم' : 'Highest day';
  String get peakHour => ar ? 'أعلى ساعة' : 'Peak hour';
  String get couplets => ar ? 'Couplets (ضربتين متتاليتين)' : 'Couplets';
  String get triplets => ar ? 'Triplets (ثلاث ضربات متتالية)' : 'Triplets';
  String get nsvt => ar ? 'NSVT (تسرّع بطيني قصير)' : 'NSVT';
  String get sustainedVt => ar ? 'Sustained VT (تسرّع بطيني 30 ثانية أو أكثر)' : 'Sustained VT (30 s or more)';
  String get bigeminy => ar ? 'Bigeminy (نوبات تناوب ثنائي)' : 'Bigeminy episodes';
  String get trigeminy => ar ? 'Trigeminy (نوبات تناوب ثلاثي)' : 'Trigeminy episodes';
  String get pac => ar ? 'PAC (ضربات أذينية مبكرة)' : 'PAC';
  String get af => ar ? 'AF/AFL (رجفان أو رفرفة أذينية)' : 'AF/AFL';

  String get alerts => ar ? 'التنبيهات' : 'Alerts';
  String get noAlerts => ar ? 'لا توجد تنبيهات' : 'No alerts';

  /// AlertStrings' name and the kind code, as the recording PDF titles an
  /// alert strip.
  String alertLine(AiAlertRow a) {
    final tier = alertKinds[a.kind]?.tier ?? _tierOfSeverity(a.severity);
    return '${when(a.at)} · ${AlertStrings(ar).forPatient(a.kind, tier)} (${a.kind})';
  }

  static AlertTier _tierOfSeverity(String s) => switch (s) {
        'critical' => AlertTier.emergent,
        'warning' => AlertTier.urgent,
        _ => AlertTier.tech,
      };

  String get examples => ar ? 'مقاطع نموذجية' : 'Example strips';
  String get stripNone => ar ? 'لا يوجد' : 'None';
  String get stripNotYet => ar ? 'المقطع لسا ما وصل' : 'Strip not received yet';
  String get stripFailed => ar ? 'تعذر تحميل المقطع' : 'The strip could not be downloaded';
  String stripOnPage(String when) => ar ? 'مقطع $when، في صفحات المقاطع' : 'strip at $when, on the strip pages';
  String get stripFooter => ar
      ? 'قطب واحد من لاصقة منجي، 25 mm/s. النبضة المستطيلة في بداية كل سطر = 1 mV.'
      : 'Single lead from the Munji patch, 25 mm/s. The square pulse at the start of each row is 1 mV.';
  String stripKind(String kind) => switch (kind) {
        'PVC' => pvc,
        'PAC' => pac,
        'couplet' => ar ? 'Couplet (ضربتين متتاليتين)' : 'Couplet',
        'triplet' => ar ? 'Triplet (ثلاث ضربات متتالية)' : 'Triplet',
        'NSVT' => nsvt,
        'bigeminy' => ar ? 'Bigeminy (تناوب ثنائي)' : 'Bigeminy',
        'trigeminy' => ar ? 'Trigeminy (تناوب ثلاثي)' : 'Trigeminy',
        _ => kind,
      };

  String get signalNotes => ar ? 'ملاحظات على الإشارة' : 'Signal notes';
  String get smallSignalNote => ar
      ? 'الإشارة صغيرة في جزء من التسجيل، والعدّ قد يكون أقل دقة'
      : 'The signal was small in part of the recording, so the counts may be less accurate';
  String get baselineWideNote => ar
      ? 'شكل النبض الأساسي عريض، وعدّ الضربات البطينية قد يكون أقل دقة'
      : 'The usual beat is wide, so the count of ventricular beats may be less accurate';
}

/// What a line of the PDF's analysis section is.
enum AiPdfLineKind { title, strong, text, row, sub, note }

/// One line of the PDF's analysis section: a row has its finding in [text]
/// and its value in [value].
class AiPdfLine {
  const AiPdfLine(this.kind, this.text, [this.value]);

  final AiPdfLineKind kind;
  final String text;
  final String? value;

  @override
  String toString() => value == null ? text : '$text: $value';
}
