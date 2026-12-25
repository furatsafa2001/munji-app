import 'dart:typed_data';

import 'package:flutter/services.dart' show rootBundle;
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

import 'device_config.dart';
import 'ecg_capture.dart';
import 'history_data.dart';
import 'report_data.dart';

/// A run of text on the header or the scale line.
///
/// A left-to-right value ([ltr]: a date, a number with its unit, a serial)
/// is drawn in its own left-to-right widget. Anything else is drawn in the
/// page's direction. No widget holds both directions, so the bidi algorithm
/// never reorders a value's parts. The pdf package shapes and orders Arabic
/// only inside a right-to-left widget, so text that may be Arabic (a label,
/// a patient's name, an Arabic note) is never marked [ltr].
class PdfPiece {
  const PdfPiece(this.text, {this.ltr = false});

  final String text;
  final bool ltr;

  @override
  String toString() => ltr ? 'ltr($text)' : text;
}

/// One header field: its label in the page's language (none for the
/// serial) and its value.
class HeaderField {
  const HeaderField(this.label, this.value);

  final String? label;
  final List<PdfPiece> value;
}

enum RowEdge { top, bottom }

/// Consecutive samples of one row that fall past the same edge of the row.
/// [first] and [last] are sample indexes, both inclusive.
class CutRun {
  const CutRun(this.first, this.last, this.edge);

  final int first;
  final int last;
  final RowEdge edge;
}

/// The paper's vertical scale, as pure functions so it can be tested without
/// building a PDF. Heights are in mm above the row's bottom edge.
///
/// The gain is chosen, as on an ECG machine's gain setting: the largest of
/// the offered gains at which every sample of the recording fits its row.
/// One gain for a whole set of pages, so every row of the set is read at the
/// same scale. Only if even the smallest gain does not fit are samples drawn
/// on the edge, and each such run is marked and counted.
class EcgScale {
  EcgScale._();

  /// Where a row's baseline sits, as a fraction of its height from the bottom.
  static const double baselineAt = 0.4;

  static const List<double> standardGains = [10, 5];
  static const List<double> magnifiedGains = [20, 10, 5];

  /// A sample exactly on the edge fits. The slack keeps float rounding
  /// (0.4 x 50 is 20.000000000000004) from pushing it out.
  static const double _slackMm = 1e-6;

  /// The row's baseline: the median of its samples, in mV. The median, not
  /// the mean, so a tall QRS does not pull the baseline up.
  static double baseline(EcgRecordingData data, int from, int to) {
    if (to <= from) return 0;
    final v = Float64List(to - from);
    for (var k = from; k < to; k++) {
      v[k - from] = data.mvAt(k);
    }
    v.sort();
    final n = v.length;
    return n.isOdd ? v[n ~/ 2] : (v[n ~/ 2 - 1] + v[n ~/ 2]) / 2;
  }

  /// A sample's height in its row, not clamped: below 0 or above [rowMm] it
  /// is past the row's edge.
  static double sampleY({
    required double mv,
    required double baselineMv,
    required double mmPerMv,
    required double rowMm,
  }) =>
      rowMm * baselineAt + (mv - baselineMv) * mmPerMv;

  /// The edge [yMm] is past, or null when it is inside the row (or on its edge).
  static RowEdge? pastEdge(double yMm, double rowMm) {
    if (yMm > rowMm + _slackMm) return RowEdge.top;
    if (yMm < -_slackMm) return RowEdge.bottom;
    return null;
  }

  /// Where a sample is drawn: on the edge when it is past it.
  static double drawnY(double yMm, double rowMm) => yMm.clamp(0.0, rowMm).toDouble();

  /// The [from, to) sample ranges of the rows a set of pages cuts the
  /// recording into.
  static List<(int, int)> rows(int sampleCount, int perRow) => [
        for (var from = 0; from < sampleCount; from += perRow)
          (from, (from + perRow).clamp(0, sampleCount).toInt()),
      ];

  /// The runs of samples of one row that are past its edge at [mmPerMv].
  static List<CutRun> cutRuns({
    required EcgRecordingData data,
    required int from,
    required int to,
    required double baselineMv,
    required double mmPerMv,
    required double rowMm,
  }) {
    final runs = <CutRun>[];
    int? start;
    RowEdge? edge;
    for (var k = from; k <= to; k++) {
      final e = k == to
          ? null
          : pastEdge(
              sampleY(mv: data.mvAt(k), baselineMv: baselineMv, mmPerMv: mmPerMv, rowMm: rowMm),
              rowMm,
            );
      if (e != edge) {
        if (edge != null) runs.add(CutRun(start!, k - 1, edge));
        start = k;
        edge = e;
      }
    }
    return runs;
  }

  /// How many runs are cut over the whole recording, rows of [perRow]
  /// samples, at [mmPerMv].
  static int cutCount({
    required EcgRecordingData data,
    required int perRow,
    required double mmPerMv,
    required double rowMm,
  }) {
    var n = 0;
    for (final (from, to) in rows(data.samples.length, perRow)) {
      n += cutRuns(
        data: data,
        from: from,
        to: to,
        baselineMv: baseline(data, from, to),
        mmPerMv: mmPerMv,
        rowMm: rowMm,
      ).length;
    }
    return n;
  }

  /// The largest of [gains] (largest first) at which every sample fits its
  /// row; the smallest when none does.
  static double chooseGain({
    required EcgRecordingData data,
    required int perRow,
    required double rowMm,
    required List<double> gains,
  }) {
    for (final g in gains) {
      if (cutCount(data: data, perRow: perRow, mmPerMv: g, rowMm: rowMm) == 0) return g;
    }
    return gains.last;
  }

  /// The calibration pulse is 1 mV at the chosen gain.
  static double pulseHeightMm(double mmPerMv) => 1.0 * mmPerMv;
}

/// One recording for a doctor, on A4 landscape:
///
///   page 1   the standard strip: 25 mm/s, three 10-second rows, at 10 mm/mV
///            (5 mm/mV when a beat would not fit), the scale every ECG ruler
///            and every cardiologist reads
///   page 2+  the same signal magnified: 50 mm/s, 5 seconds per row, at
///            20 mm/mV (x2), else 10 or 5 mm/mV, for P waves, QRS width and
///            intervals
///
/// Every row starts with a 1 mV calibration pulse drawn at the page's gain,
/// so the scale can be checked on the paper itself, and every page states
/// its scale and the filter band ([DeviceConfig.filterBandLabel]).
class RecordingPdf {
  static const double standardRowMm = 40;
  static const double magnifiedRowMm = 50;

  static String _num(double v) => v == v.roundToDouble() ? v.toInt().toString() : v.toString();

  /// The info line's fields, in reading order.
  static List<HeaderField> headerFields({
    required Recording recording,
    required EcgRecordingData data,
    required String patientName,
    required bool arabic,
  }) {
    final at = recording.startedAt.toUtc().add(Riyadh.offset);
    String two(int n) => n.toString().padLeft(2, '0');
    final when = '${at.year}-${two(at.month)}-${two(at.day)}  ${two(at.hour)}:${two(at.minute)}';
    final hr = recording.avgHr == null ? '-' : '${recording.avgHr!.round()} bpm';
    final secs = data.duration.inSeconds;
    // 30 seconds is ultra-short HRV; say so, so it is read as an estimate
    final List<PdfPiece> hrv;
    if (recording.rmssd == null) {
      hrv = const [PdfPiece('-', ltr: true)];
    } else if (arabic) {
      // the duration stays in the left-to-right value, so no number of the
      // Arabic note sits next to the value's own number
      hrv = [
        PdfPiece('${recording.rmssd!.round()} ms (RMSSD, $secs s)', ltr: true),
        const PdfPiece('قياس قصير'),
      ];
    } else {
      hrv = [PdfPiece('${recording.rmssd!.round()} ms (RMSSD, $secs s, short-term)', ltr: true)];
    }
    return [
      // a name may be Arabic, so it stays in the page's direction
      HeaderField(arabic ? 'المريض' : 'Patient', [PdfPiece(patientName.isEmpty ? '-' : patientName)]),
      HeaderField(arabic ? 'التاريخ' : 'Date', [PdfPiece(when, ltr: true)]),
      HeaderField(arabic ? 'متوسط النبض' : 'Avg HR', [PdfPiece(hr, ltr: true)]),
      HeaderField('HRV', hrv),
      HeaderField(arabic ? 'المدة' : 'Duration', [PdfPiece('$secs s', ltr: true)]),
      if (recording.deviceSerial != null) HeaderField(null, [PdfPiece(recording.deviceSerial!, ltr: true)]),
    ];
  }

  /// The scale line of a set of pages, in reading order.
  static List<PdfPiece> scaleLine({
    required bool arabic,
    required bool magnified,
    required double mmPerSec,
    required double mmPerMv,
    required int cut,
  }) {
    final String title;
    if (!magnified) {
      title = arabic ? 'المقياس القياسي:' : 'Standard scale:';
    } else if (mmPerMv == 20) {
      title = arabic ? 'مكبّر ×2:' : 'Magnified x2:';
    } else {
      title = arabic ? 'مكبّر:' : 'Magnified:';
    }
    return [
      PdfPiece(title),
      PdfPiece('${_num(mmPerSec)} mm/s', ltr: true),
      const PdfPiece('·'),
      PdfPiece('${_num(mmPerMv)} mm/mV', ltr: true),
      const PdfPiece('·'),
      PdfPiece(arabic ? 'الترشيح' : 'Filter'),
      const PdfPiece(DeviceConfig.filterBandLabel, ltr: true),
      if (cut > 0) PdfPiece(arabic ? '($cut قمة مقصوصة عند حد السطر)' : "($cut cut at the row's edge)"),
    ];
  }

  static pw.Widget pieceWidget(PdfPiece p, pw.TextStyle style) {
    final text = pw.Text(p.text, style: style);
    return p.ltr ? pw.Directionality(textDirection: pw.TextDirection.ltr, child: text) : text;
  }

  // Gaps close to the spaces the info line and the scale line used to hold:
  // five spaces between fields and one inside a field, at 9 pt; one space
  // between the scale line's parts, at 10 pt bold.
  static const double _fieldGap = 11;
  static const double _labelGap = 2.4;
  static const double _scaleGap = 2.7;

  static const _infoStyle = pw.TextStyle(fontSize: 9);

  /// A label and its colon, as two texts in a tight Row. The Row places the
  /// colon after the label in either direction; inside one text, the pdf
  /// package's bidi leaves a colon after a Latin label (HRV) on the wrong
  /// side of a right-to-left page.
  static pw.Widget labelWidget(String label, pw.TextStyle style) => pw.Row(
        mainAxisSize: pw.MainAxisSize.min,
        children: [pw.Text(label, style: style), pw.Text(':', style: style)],
      );

  /// The info line: one widget per field, in a Wrap.
  static pw.Widget infoLine(List<HeaderField> fields) => pw.Wrap(
        spacing: _fieldGap,
        runSpacing: 2,
        children: [
          for (final f in fields)
            pw.Row(
              mainAxisSize: pw.MainAxisSize.min,
              children: [
                if (f.label != null) labelWidget(f.label!, _infoStyle),
                for (final (i, p) in f.value.indexed) ...[
                  if (i > 0 || f.label != null) pw.SizedBox(width: _labelGap),
                  pieceWidget(p, _infoStyle),
                ],
              ],
            ),
        ],
      );

  /// The scale line: one widget per part, in a Wrap.
  static pw.Widget scaleLineWidget(List<PdfPiece> pieces, pw.TextStyle style) => pw.Wrap(
        spacing: _scaleGap,
        runSpacing: 2,
        children: [for (final p in pieces) pieceWidget(p, style)],
      );

  static Future<Uint8List> build({
    required Recording recording,
    required EcgRecordingData data,
    required String patientName,
    required bool arabic,
  }) async {
    final regular = pw.Font.ttf(await rootBundle.load('assets/fonts/Tajawal-Regular.ttf'));
    final bold = pw.Font.ttf(await rootBundle.load('assets/fonts/Tajawal-Bold.ttf'));
    final doc = pw.Document(
      title: arabic ? 'تسجيل تخطيط القلب' : 'ECG recording',
      author: 'Munji',
      theme: pw.ThemeData.withFont(base: regular, bold: bold),
    );

    const blue = PdfColor.fromInt(0xFF00537A);
    const muted = PdfColor.fromInt(0xFF6B7C8F);
    const minor = PdfColor.fromInt(0xFFF6DCDC);
    const major = PdfColor.fromInt(0xFFE9AEAE);
    const tickRed = PdfColor.fromInt(0xFFD0021B);

    const mm = PdfPageFormat.mm;
    final fields = headerFields(recording: recording, data: data, patientName: patientName, arabic: arabic);

    // One row of paper at a given scale, with its calibration pulse.
    pw.Widget strip({
      required int from,
      required int to,
      required double seconds,
      required double mmPerSec,
      required double mmPerMv,
      required double heightMm,
    }) {
      final w = seconds * mmPerSec * mm;
      final h = heightMm * mm;
      final pulseW = 0.2 * mmPerSec * mm + 4 * mm;

      void grid(PdfGraphics g, PdfPoint size) {
        for (var i = 0; i * mm <= size.x + 0.01; i++) {
          g
            ..setStrokeColor(i % 5 == 0 ? major : minor)
            ..setLineWidth(i % 5 == 0 ? 0.6 : 0.25)
            ..moveTo(i * mm, 0)
            ..lineTo(i * mm, size.y)
            ..strokePath();
        }
        for (var j = 0; j * mm <= size.y + 0.01; j++) {
          g
            ..setStrokeColor(j % 5 == 0 ? major : minor)
            ..setLineWidth(j % 5 == 0 ? 0.6 : 0.25)
            ..moveTo(0, j * mm)
            ..lineTo(size.x, j * mm)
            ..strokePath();
        }
      }

      final pulse = pw.CustomPaint(
        size: PdfPoint(pulseW, h),
        painter: (g, size) {
          grid(g, size);
          // PDF y grows upwards
          final base = heightMm * EcgScale.baselineAt * mm;
          final top = base + EcgScale.pulseHeightMm(mmPerMv) * mm; // 1 mV
          final x0 = 2 * mm;
          final x1 = x0 + 0.2 * mmPerSec * mm; // 0.2 s wide
          g
            ..setStrokeColor(PdfColors.black)
            ..setLineWidth(0.8)
            ..moveTo(0, base)
            ..lineTo(x0, base)
            ..lineTo(x0, top)
            ..lineTo(x1, top)
            ..lineTo(x1, base)
            ..lineTo(size.x, base)
            ..strokePath();
        },
      );

      final trace = pw.CustomPaint(
        size: PdfPoint(w, h),
        painter: (g, size) {
          grid(g, size);
          if (to <= from) return;
          final baseMv = EcgScale.baseline(data, from, to);
          final perRow = seconds * data.sampleRateHz;
          double xOf(num k) => (k - from) / perRow * size.x;
          g
            ..setStrokeColor(PdfColors.black)
            ..setLineWidth(0.8);
          for (var k = from; k < to; k++) {
            final yMm = EcgScale.sampleY(mv: data.mvAt(k), baselineMv: baseMv, mmPerMv: mmPerMv, rowMm: heightMm);
            final y = EcgScale.drawnY(yMm, heightMm) * mm;
            if (k == from) {
              g.moveTo(xOf(k), y);
            } else {
              g.lineTo(xOf(k), y);
            }
          }
          g.strokePath();

          // a short red tick at the edge for each run drawn on it
          final runs = EcgScale.cutRuns(
              data: data, from: from, to: to, baselineMv: baseMv, mmPerMv: mmPerMv, rowMm: heightMm);
          if (runs.isEmpty) return;
          g
            ..setStrokeColor(tickRed)
            ..setLineWidth(1.4);
          for (final r in runs) {
            final x = xOf((r.first + r.last) / 2);
            final edge = r.edge == RowEdge.top ? size.y : 0.0;
            final inward = r.edge == RowEdge.top ? -2.5 * mm : 2.5 * mm;
            g
              ..moveTo(x, edge)
              ..lineTo(x, edge + inward)
              ..strokePath();
          }
        },
      );

      return pw.Row(children: [pulse, trace]);
    }

    pw.Widget header(List<PdfPiece> scale) => pw.Column(
          crossAxisAlignment: pw.CrossAxisAlignment.start,
          children: [
            pw.Row(
              mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
              children: [
                pw.Text(arabic ? 'تسجيل تخطيط القلب' : 'ECG recording',
                    style: pw.TextStyle(fontSize: 14, fontWeight: pw.FontWeight.bold, color: blue)),
                pw.Text('Munji', style: pw.TextStyle(fontSize: 13, fontWeight: pw.FontWeight.bold, color: blue)),
              ],
            ),
            pw.SizedBox(height: 4),
            infoLine(fields),
            pw.SizedBox(height: 4),
            scaleLineWidget(scale, pw.TextStyle(fontSize: 10, fontWeight: pw.FontWeight.bold, color: blue)),
            pw.SizedBox(height: 6),
          ],
        );

    final footer = pw.Text(
      arabic
          ? 'قطب واحد من لاصقة منجي. النبضة المستطيلة في بداية كل سطر = 1 mV. للمتابعة فقط، وليس تشخيصًا طبيًا.'
          : 'Single lead from the Munji patch. The square pulse at the start of each row is 1 mV. For monitoring only, not a diagnosis.',
      style: const pw.TextStyle(fontSize: 7.5, color: muted),
    );

    pw.Widget rowWithLabel(double startSec, pw.Widget s) => pw.Directionality(
          textDirection: pw.TextDirection.ltr,
          child: pw.Row(children: [
            pw.SizedBox(
              width: 22,
              child: pw.Text('${startSec.toStringAsFixed(0)}s',
                  style: const pw.TextStyle(fontSize: 7, color: muted)),
            ),
            s,
          ]),
        );

    void addPages({
      required bool magnified,
      required double seconds,
      required double mmPerSec,
      required List<double> gains,
      required double heightMm,
      required int rowsPerPage,
    }) {
      final perRow = (seconds * data.sampleRateHz).round();
      final gain = EcgScale.chooseGain(data: data, perRow: perRow, rowMm: heightMm, gains: gains);
      final cut = EcgScale.cutCount(data: data, perRow: perRow, mmPerMv: gain, rowMm: heightMm);
      final scale = scaleLine(arabic: arabic, magnified: magnified, mmPerSec: mmPerSec, mmPerMv: gain, cut: cut);
      final rows = (data.samples.length / perRow).ceil();
      for (var first = 0; first < rows; first += rowsPerPage) {
        final last = (first + rowsPerPage).clamp(0, rows);
        doc.addPage(pw.Page(
          pageFormat: PdfPageFormat.a4.landscape,
          margin: const pw.EdgeInsets.all(20),
          textDirection: arabic ? pw.TextDirection.rtl : pw.TextDirection.ltr,
          build: (ctx) => pw.Column(
            crossAxisAlignment: pw.CrossAxisAlignment.start,
            children: [
              header(scale),
              for (var r = first; r < last; r++) ...[
                rowWithLabel(
                  r * seconds,
                  strip(
                    from: r * perRow,
                    to: ((r + 1) * perRow).clamp(0, data.samples.length),
                    seconds: seconds,
                    mmPerSec: mmPerSec,
                    mmPerMv: gain,
                    heightMm: heightMm,
                  ),
                ),
                pw.SizedBox(height: 5),
              ],
              pw.Spacer(),
              footer,
            ],
          ),
        ));
      }
    }

    // page 1: the standard strip, 40 mm rows
    addPages(
      magnified: false,
      seconds: 10,
      mmPerSec: 25,
      gains: EcgScale.standardGains,
      heightMm: standardRowMm,
      rowsPerPage: 3,
    );

    // then the same signal magnified: twice the speed, and twice the gain
    // when every beat fits at it
    addPages(
      magnified: true,
      seconds: 5,
      mmPerSec: 50,
      gains: EcgScale.magnifiedGains,
      heightMm: magnifiedRowMm,
      rowsPerPage: 3,
    );

    return doc.save();
  }
}
