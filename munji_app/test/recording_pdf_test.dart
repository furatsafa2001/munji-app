// The recording PDF: the header's direction, the chosen gain, the median
// baseline and the cut marks. Synthetic signals only: 30 s at 250 Hz, 0 mV
// with a 5-sample spike at the start of every second (samples 250k to
// 250k + 4, k = 0..29), so no spike crosses a row's edge and each row's
// median baseline is 0. One sample unit is 1 uV, so the heights are exact.
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/services/device_config.dart';
import 'package:munji_app/services/ecg_capture.dart';
import 'package:munji_app/services/history_data.dart';
import 'package:munji_app/services/recording_pdf.dart';
import 'package:pdf/widgets.dart' as pw;

const rate = 250;
const standardPerRow = 10 * rate; // 10 s rows
const magnifiedPerRow = 5 * rate; // 5 s rows

EcgRecordingData recordingOf(Int16List samples) => EcgRecordingData(
      startedAt: DateTime.utc(2026, 12, 25, 11, 30),
      sampleRateHz: rate,
      uvPerLsb: 1.0,
      samples: samples,
    );

EcgRecordingData spikes(double mv) {
  final s = Int16List(30 * rate);
  for (var k = 0; k < 30; k++) {
    for (var i = 0; i < 5; i++) {
      s[250 * k + i] = (mv * 1000).round();
    }
  }
  return recordingOf(s);
}

final recording = Recording(
  id: 'test',
  startedAt: DateTime.utc(2026, 12, 25, 11, 30),
  durationSec: 30,
  storagePath: 'test',
  avgHr: 72,
  rmssd: 42,
  saved: false,
  kind: 'manual',
  deviceSerial: 'MUNJI-TEST',
);

double standardGain(EcgRecordingData d) => EcgScale.chooseGain(
    data: d, perRow: standardPerRow, rowMm: RecordingPdf.standardRowMm, gains: EcgScale.standardGains);

double magnifiedGain(EcgRecordingData d) => EcgScale.chooseGain(
    data: d, perRow: magnifiedPerRow, rowMm: RecordingPdf.magnifiedRowMm, gains: EcgScale.magnifiedGains);

int standardCut(EcgRecordingData d) => EcgScale.cutCount(
    data: d, perRow: standardPerRow, mmPerMv: standardGain(d), rowMm: RecordingPdf.standardRowMm);

int magnifiedCut(EcgRecordingData d) => EcgScale.cutCount(
    data: d, perRow: magnifiedPerRow, mmPerMv: magnifiedGain(d), rowMm: RecordingPdf.magnifiedRowMm);

/// The scale line of each set of pages, built the way the PDF builds it.
List<PdfPiece> scaleOf(EcgRecordingData d, {required bool arabic, required bool magnified}) =>
    RecordingPdf.scaleLine(
      arabic: arabic,
      magnified: magnified,
      mmPerSec: magnified ? 50 : 25,
      mmPerMv: magnified ? magnifiedGain(d) : standardGain(d),
      cut: magnified ? magnifiedCut(d) : standardCut(d),
    );

final arabicLetters = RegExp('[\u0600-\u06FF]');
final directionMarks = RegExp('[\u200E\u200F\u202A-\u202E\u2066-\u2069\u061C]');

String textOf(pw.Widget w) => ((w as pw.RichText).text as pw.TextSpan).text!;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('gain', () {
    // Room above the baseline: 24 mm (standard), 30 mm (magnified);
    // below: 16 mm and 20 mm.

    // G1: +1.4 mV. Expected: standard 10, magnified 20, 0 cut runs.
    // Result: standard 10, magnified 20, 0 and 0 cut runs. Passed.
    test('G1 +1.4 mV', () {
      final d = spikes(1.4);
      expect(standardGain(d), 10);
      expect(magnifiedGain(d), 20);
      expect(standardCut(d), 0);
      expect(magnifiedCut(d), 0);
    });

    // G2: +2.0 mV. Expected: standard 10, magnified 10, 0 cut runs.
    // Result: standard 10, magnified 10, 0 and 0 cut runs. Passed.
    test('G2 +2.0 mV', () {
      final d = spikes(2.0);
      expect(standardGain(d), 10);
      expect(magnifiedGain(d), 10);
      expect(standardCut(d), 0);
      expect(magnifiedCut(d), 0);
    });

    // G3: +2.9 mV. Expected: standard 5, magnified 10, 0 cut runs.
    // Result: standard 5, magnified 10, 0 and 0 cut runs. Passed.
    test('G3 +2.9 mV', () {
      final d = spikes(2.9);
      expect(standardGain(d), 5);
      expect(magnifiedGain(d), 10);
      expect(standardCut(d), 0);
      expect(magnifiedCut(d), 0);
    });

    // G4: -1.2 mV. Expected: standard 10, magnified 10, 0 cut runs.
    // Result: standard 10, magnified 10, 0 and 0 cut runs. Passed.
    test('G4 -1.2 mV', () {
      final d = spikes(-1.2);
      expect(standardGain(d), 10);
      expect(magnifiedGain(d), 10);
      expect(standardCut(d), 0);
      expect(magnifiedCut(d), 0);
    });

    // G5: +7.0 mV. Expected: standard 5, magnified 5; 30 cut runs on each
    // set of pages, one per spike, all at the top edge.
    // Result: standard 5, magnified 5; 30 and 30 cut runs, each at the top
    // edge, 5 samples long, starting at 250k. Passed.
    test('G5 +7.0 mV', () {
      final d = spikes(7.0);
      expect(standardGain(d), 5);
      expect(magnifiedGain(d), 5);
      expect(standardCut(d), 30);
      expect(magnifiedCut(d), 30);
      for (final (perRow, rowMm) in [
        (standardPerRow, RecordingPdf.standardRowMm),
        (magnifiedPerRow, RecordingPdf.magnifiedRowMm),
      ]) {
        final runs = [
          for (final (from, to) in EcgScale.rows(d.samples.length, perRow))
            ...EcgScale.cutRuns(data: d, from: from, to: to, baselineMv: 0, mmPerMv: 5, rowMm: rowMm),
        ];
        expect(runs.map((r) => r.first), [for (var k = 0; k < 30; k++) 250 * k]);
        expect(runs.every((r) => r.last - r.first == 4 && r.edge == RowEdge.top), isTrue);
      }
    });
  });

  // B1: a 10 s row of 0 mV with 10% of its samples (250 of 2,500) at +2 mV.
  // Expected: baseline 0 (the median); the mean would be 0.2.
  // Result: baseline 0; the mean 0.2. Passed.
  test('B1 the baseline is the median', () {
    final s = Int16List(standardPerRow);
    for (var i = 0; i < standardPerRow; i += 10) {
      s[i] = 2000;
    }
    final d = recordingOf(s);
    var sum = 0.0;
    for (var k = 0; k < s.length; k++) {
      sum += d.mvAt(k);
    }
    expect(sum / s.length, closeTo(0.2, 1e-12));
    expect(EcgScale.baseline(d, 0, s.length), 0);
  });

  // Y1: the y of every sample of G1 to G4, at the chosen gains, on both sets
  // of pages. Expected: inside the row (0 to the row's height, the edge
  // included), drawn where it is (no clamping), and no row has a cut run,
  // so none sits on a red tick.
  // Result: all 4 x 2 x 7,500 samples inside their rows, none clamped, no
  // cut run in any row. Passed.
  test('Y1 every sample of G1 to G4 is inside its row', () {
    for (final mv in [1.4, 2.0, 2.9, -1.2]) {
      final d = spikes(mv);
      for (final (perRow, rowMm, gain) in [
        (standardPerRow, RecordingPdf.standardRowMm, standardGain(d)),
        (magnifiedPerRow, RecordingPdf.magnifiedRowMm, magnifiedGain(d)),
      ]) {
        for (final (from, to) in EcgScale.rows(d.samples.length, perRow)) {
          final base = EcgScale.baseline(d, from, to);
          expect(base, 0, reason: '$mv mV, row from $from');
          for (var k = from; k < to; k++) {
            final y = EcgScale.sampleY(mv: d.mvAt(k), baselineMv: base, mmPerMv: gain, rowMm: rowMm);
            expect(EcgScale.pastEdge(y, rowMm), isNull, reason: '$mv mV, sample $k, y $y');
            expect(EcgScale.drawnY(y, rowMm), closeTo(y, 1e-9), reason: '$mv mV, sample $k');
          }
          expect(
            EcgScale.cutRuns(data: d, from: from, to: to, baselineMv: base, mmPerMv: gain, rowMm: rowMm),
            isEmpty,
          );
        }
      }
    }
  });

  // C1: the calibration pulse of G2's magnified pages.
  // Expected: 10 mm high (1 mV at the chosen 10 mm/mV).
  // Result: 10 mm. Passed.
  test('C1 the pulse is drawn at the chosen gain', () {
    expect(EcgScale.pulseHeightMm(magnifiedGain(spikes(2.0))), 10);
  });

  // L1: the scale lines of G2 and G5, in Arabic and in English.
  // Expected:
  //   G2 standard   'Standard scale:' / 'المقياس القياسي:', 25 mm/s, 10 mm/mV
  //   G2 magnified  'Magnified:' / 'مكبّر:' (no x2), 50 mm/s, 10 mm/mV
  //   G5 both       5 mm/mV, and "(30 cut at the row's edge)" /
  //                 '(30 قمة مقصوصة عند حد السطر)'
  //   all           the band piece is DeviceConfig.filterBandLabel, in its
  //                 own left-to-right piece; no left-to-right piece holds an
  //                 Arabic letter; no piece holds a Unicode direction mark.
  //   and G1's magnified pages, at 20 mm/mV, still say 'Magnified x2:' /
  //   'مكبّر ×2:'.
  // Result: every line as expected, in both languages. Passed.
  test('L1 the scale lines state the real gain, the cut count and the band', () {
    final g2 = spikes(2.0);
    final g5 = spikes(7.0);
    List<String> texts(List<PdfPiece> p) => [for (final x in p) x.text];

    expect(texts(scaleOf(g2, arabic: false, magnified: false)),
        ['Standard scale:', '25 mm/s', '·', '10 mm/mV', '·', 'Filter', '0.5-40 Hz']);
    expect(texts(scaleOf(g2, arabic: true, magnified: false)),
        ['المقياس القياسي:', '25 mm/s', '·', '10 mm/mV', '·', 'الترشيح', '0.5-40 Hz']);
    expect(texts(scaleOf(g2, arabic: false, magnified: true)),
        ['Magnified:', '50 mm/s', '·', '10 mm/mV', '·', 'Filter', '0.5-40 Hz']);
    expect(texts(scaleOf(g2, arabic: true, magnified: true)),
        ['مكبّر:', '50 mm/s', '·', '10 mm/mV', '·', 'الترشيح', '0.5-40 Hz']);

    for (final magnified in [false, true]) {
      final speed = magnified ? '50 mm/s' : '25 mm/s';
      expect(texts(scaleOf(g5, arabic: false, magnified: magnified)), [
        magnified ? 'Magnified:' : 'Standard scale:',
        speed, '·', '5 mm/mV', '·', 'Filter', '0.5-40 Hz', "(30 cut at the row's edge)",
      ]);
      expect(texts(scaleOf(g5, arabic: true, magnified: magnified)), [
        magnified ? 'مكبّر:' : 'المقياس القياسي:',
        speed, '·', '5 mm/mV', '·', 'الترشيح', '0.5-40 Hz', '(30 قمة مقصوصة عند حد السطر)',
      ]);
    }

    expect(scaleOf(spikes(1.4), arabic: false, magnified: true).first.text, 'Magnified x2:');
    expect(scaleOf(spikes(1.4), arabic: true, magnified: true).first.text, 'مكبّر ×2:');

    for (final d in [g2, g5]) {
      for (final arabic in [true, false]) {
        for (final magnified in [false, true]) {
          final line = scaleOf(d, arabic: arabic, magnified: magnified);
          final band = line.singleWhere((p) => p.text == DeviceConfig.filterBandLabel);
          expect(band.ltr, isTrue);
          for (final p in line) {
            expect(p.text.contains(directionMarks), isFalse, reason: p.text);
            if (p.ltr) expect(p.text.contains(arabicLetters), isFalse, reason: p.text);
            if (p.text.endsWith('mm/s') || p.text.endsWith('mm/mV')) expect(p.ltr, isTrue, reason: p.text);
          }
        }
      }
    }
  });

  // H1: the header of an Arabic and an English PDF.
  //
  // Revised after the visual check, with the owner's approval. Version 1 expected
  // each label as one text '<label>:', and the Arabic HRV value as
  // '42 ms (RMSSD)' followed by the note '30 ث، قياس قصير'; it passed on its
  // first run. The page images then showed two faults it did not catch: the
  // colon of 'HRV:' drawn on the wrong side on the Arabic page, and the
  // note's '30' sitting next to '42 ms'. The code changed, and so did this
  // test; no check was dropped.
  //
  // Expected (version 2): the info line is a Wrap of one Row per field; each
  // Row holds first its label (if any) as a tight Row of two texts, the
  // label and ':', in the page's direction, and then each value piece;
  // every left-to-right value (the date, the heart rate, the HRV, the
  // duration, the serial) is a pw.Directionality(ltr) whose only child is a
  // Text of that value alone; the Arabic HRV is '42 ms (RMSSD, 30 s)' (ltr)
  // then 'قياس قصير', and no page-direction value holds a digit; no
  // left-to-right widget holds an Arabic letter; no text holds a direction
  // mark; and both PDFs build (start with %PDF, 3 pages each: 1 standard +
  // 2 magnified).
  // Result (version 2): as expected in both languages; both PDFs built,
  // 3 pages each. Passed.
  test('H1 each header value is its own left-to-right widget', () async {
    for (final arabic in [true, false]) {
      final d = spikes(2.0);
      final fields =
          RecordingPdf.headerFields(recording: recording, data: d, patientName: 'Test', arabic: arabic);
      final line = RecordingPdf.infoLine(fields) as pw.Wrap;
      expect(line.children, hasLength(fields.length));

      final ltrValues = <String>[];
      for (final (i, row) in line.children.indexed) {
        final f = fields[i];
        var parts = (row as pw.Row).children.where((w) => w is! pw.SizedBox).toList();
        if (f.label != null) {
          final label = parts.first as pw.Row;
          expect(label.children, hasLength(2));
          expect(textOf(label.children[0]), f.label);
          expect(textOf(label.children[1]), ':');
          parts = parts.sublist(1);
        }
        final pieces = f.value;
        expect(parts, hasLength(pieces.length));
        for (final (j, w) in parts.indexed) {
          final p = pieces[j];
          if (!p.ltr && f.label != null && f.label != (arabic ? 'المريض' : 'Patient')) {
            expect(p.text.contains(RegExp('[0-9]')), isFalse, reason: p.text);
          }
          if (p.ltr) {
            expect(w, isA<pw.Directionality>());
            final dir = w as pw.Directionality;
            expect(dir.textDirection, pw.TextDirection.ltr);
            expect(textOf(dir.child), p.text);
            expect(p.text.contains(arabicLetters), isFalse, reason: p.text);
            ltrValues.add(p.text);
          } else {
            expect(w, isA<pw.RichText>());
            expect(textOf(w), p.text);
          }
          expect(p.text.contains(directionMarks), isFalse, reason: p.text);
        }
      }
      expect(
        ltrValues,
        arabic
            ? ['2026-12-25  14:30', '72 bpm', '42 ms (RMSSD, 30 s)', '30 s', 'MUNJI-TEST']
            : ['2026-12-25  14:30', '72 bpm', '42 ms (RMSSD, 30 s, short-term)', '30 s', 'MUNJI-TEST'],
      );
      if (arabic) {
        expect([for (final p in fields[3].value) p.text], ['42 ms (RMSSD, 30 s)', 'قياس قصير']);
      }

      final bytes = await RecordingPdf.build(recording: recording, data: d, patientName: 'Test', arabic: arabic);
      expect(String.fromCharCodes(bytes.sublist(0, 4)), '%PDF');
      final pages = RegExp(r'/Type\s*/Page[^s]').allMatches(String.fromCharCodes(bytes)).length;
      expect(pages, 3);
    }
  });
}
