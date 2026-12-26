// Task V1: the app opens alert strips and example strips.
//
// V1 to V5 and V8 read strip_v2_fixture.ecg, the R2 fixture the server's
// tests and the app's writer share (strip_upload_test.dart U1): 1,000
// samples at 250 Hz, complete 0, three gaps of 50 missing samples (flags 2,
// 3 and 4), a lead off at 450-499, and at 500 and 501 a real -32768 (written
// -32767) and 32767.
//
// V6 lists one manual, one alert and one example recording. V2 is every
// version 1 test as it was (ecg_capture_test.dart, recording_pdf_test.dart),
// and V7 is in alerts_test.dart.
//
// Each test: its expected result, written before its first run, then the
// result.
import 'dart:io';
import 'dart:typed_data';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/screens/history_screen.dart';
import 'package:munji_app/services/ecg_capture.dart';
import 'package:munji_app/services/history_data.dart';
import 'package:munji_app/services/recording_pdf.dart';
import 'package:munji_app/services/report_data.dart';
import 'package:munji_app/widgets/ecg_paper.dart';

const _fixturePath =
    '../munji-backend2/functions/test/fixtures/strip_v2_fixture.ecg';
const _fixtureStart = 1798200000000;

Uint8List _fixtureBytes() => File(_fixturePath).readAsBytesSync();
EcgRecordingData _fixture() => EcgRecordingData.parse(_fixtureBytes())!;

/// The fixture's counts, as strip_upload_test.dart makes them: null where
/// missing, -32767 for the real -32768 at 500.
List<int?> _counts() => [
      for (var i = 0; i < 1000; i++)
        if (i < 400)
          (i * 37) % 2001 - 1000
        else if (i < 450)
          null
        else if (i < 500)
          5 * (i - 450)
        else if (i == 500)
          -32767
        else if (i == 501)
          32767
        else if (i < 600)
          -(i % 100)
        else if (i < 650)
          null
        else if (i < 950)
          (i * 13) % 501 - 250
        else
          null,
    ];

/// The fixture's flags (strip_upload_test.dart's table).
List<int> _flags() => [
      for (var i = 0; i < 1000; i++)
        if (i < 400)
          0
        else if (i < 450)
          2
        else if (i < 500)
          1
        else if (i < 502)
          0
        else if (i < 600)
          -1
        else if (i < 650)
          3
        else if (i < 950)
          0
        else
          4,
    ];

bool _inGap(int i) => (i >= 400 && i < 450) || (i >= 600 && i < 650) || i >= 950;

Recording _recording(String kind, {String? resultCode, String? resultTier, String? exampleKind}) => Recording(
      id: 'r-$kind',
      startedAt: DateTime.fromMillisecondsSinceEpoch(_fixtureStart, isUtc: true),
      durationSec: 4,
      storagePath: 'patients/p1/recordings/r-$kind.ecg',
      avgHr: null,
      saved: false,
      kind: kind,
      deviceSerial: null,
      resultCode: resultCode,
      resultTier: resultTier,
      exampleKind: exampleKind,
      complete: false,
      missingSamples: 150,
    );

/// The lines a row's trace is drawn as: runs joined while no sample
/// between them is missing.
List<(int, int)> _lines(EcgRecordingData d, int from, int to) {
  final out = <(int, int)>[];
  for (final r in EcgScale.traceRuns(d, from, to)) {
    final joined = out.isNotEmpty && out.last.$2 == r.first - 1;
    if (joined) {
      out[out.length - 1] = (out.last.$1, r.last);
    } else {
      out.add((r.first, r.last));
    }
  }
  return out;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('V1 the fixture reads as version 2', () {
    // Expected (before the first run): parsed, not null; 1,000 samples at
    // 250 Hz, 4 s, started 1798200000000; complete false; 1,000 flags equal
    // to the fixture's table; missing exactly at 400-449, 600-649 and
    // 950-999 (150), mvAt NaN at each; every other sample's count as the
    // table; mvAt(0) = -1000 x uvPerLsb / 1000 = -1.52587890625 mV within
    // 1e-9; uvPerLsb the float32 1.52587890625; sample 500 = -32767 counts.
    // Result: as expected, first run (26 Dec 2026).
    final parsed = EcgRecordingData.parse(_fixtureBytes());
    expect(parsed, isNotNull);
    final d = parsed!;
    expect(d.samples.length, 1000);
    expect(d.sampleRateHz, 250);
    expect(d.duration, const Duration(seconds: 4));
    expect(d.startedAt.millisecondsSinceEpoch, _fixtureStart);
    expect(d.complete, isFalse);
    expect(d.flags, orderedEquals(_flags()));
    final counts = _counts();
    final missing = <int>[];
    for (var i = 0; i < 1000; i++) {
      if (d.isMissing(i)) {
        missing.add(i);
        expect(d.mvAt(i).isNaN, isTrue, reason: 'sample $i');
      } else {
        expect(d.samples[i], counts[i], reason: 'sample $i');
        expect(d.mvAt(i).isFinite, isTrue, reason: 'sample $i');
      }
    }
    expect(missing, [for (var i = 0; i < 1000; i++) if (_inGap(i)) i]);
    expect(missing, hasLength(150));
    expect(d.uvPerLsb, 1.52587890625);
    expect(d.mvAt(0), closeTo(-1000 * d.uvPerLsb / 1000, 1e-9));
    expect(d.mvAt(0), closeTo(-1.52587890625, 1e-9));
    expect(d.samples[500], -32767);
  });

  test('V3 a version 2 file that does not match itself is refused', () {
    // Expected (before the first run): null for each of: the fixture one
    // byte short; one byte long; its count field 999 (its size is then
    // that of 1,000 samples); the count field 0 with a 32-byte file; the
    // flag of sample 0 set to 2 while its sample is a value; the flag of
    // sample 400 set to 0 while its sample is -32768; a flag of 5; the
    // complete byte 2. The fixture itself still parses.
    // Result: as expected, first run (26 Dec 2026).
    final ok = _fixtureBytes();
    expect(EcgRecordingData.parse(ok), isNotNull);
    Uint8List changed(void Function(ByteData d) f) {
      final b = Uint8List.fromList(ok);
      f(ByteData.sublistView(b));
      return b;
    }

    const flagsAt = 32 + 2 * 1000;
    final cases = <String, Uint8List>{
      'short': Uint8List.sublistView(ok, 0, ok.length - 1),
      'long': Uint8List.fromList([...ok, 0]),
      'count 999': changed((d) => d.setUint32(12, 999, Endian.little)),
      'count 0': Uint8List.sublistView(changed((d) => d.setUint32(12, 0, Endian.little)), 0, 32),
      'flag says missing': changed((d) => d.setInt8(flagsAt, 2)),
      'flag says present': changed((d) => d.setInt8(flagsAt + 400, 0)),
      'unknown flag': changed((d) => d.setInt8(flagsAt + 10, 5)),
      'complete 2': changed((d) => d.setUint8(24, 2)),
    };
    for (final MapEntry(:key, :value) in cases.entries) {
      expect(EcgRecordingData.parse(value), isNull, reason: key);
    }
  });

  test('V4 the drawing code: a break at each gap and nowhere else', () {
    // Expected (before the first run), over the whole fixture (the PDF's
    // standard row and its magnified row each hold all 1,000 samples):
    // trace runs 0-399, 450-499 lead off, 500-599, 650-949; drawn as three
    // lines, 0-399, 450-599 and 650-949, so the trace breaks at the three
    // gaps (after 399, 599 and 949) and nowhere else, and the colour change
    // at 500 is no break. Bands: 400-449, 600-649 and 950-999 no signal
    // (three grey bands), 450-499 lead off (one).
    // On screen (2.5 s rows of 625): row 0 lines 0-399, 450-599; row 1 line
    // 650-949. The gap 600-649 crosses the rows: a band 600-624 ends row 0
    // and a band 625-649 starts row 1.
    // Labels: a 0.2 s band is 5 mm (14.17 pt) on the standard PDF row and
    // 10 mm (28.35 pt) on the magnified one, narrower than every label at
    // 6 pt (No signal 39.48, Lead off 35.76, لا توجد إشارة 54.36, القطب
    // مفصول 46.92), so the fixture's bands have none; a 1 s band on the
    // standard row (25 mm, 70.87 pt) is wide enough for each.
    // Result: as expected, first run (26 Dec 2026).
    final d = _fixture();
    expect(EcgScale.traceRuns(d, 0, 1000).map((r) => r.toString()),
        ['0-399', '450-499 lead off', '500-599', '650-949']);
    expect(_lines(d, 0, 1000), [(0, 399), (450, 599), (650, 949)]);
    final bands = EcgScale.bands(d, 0, 1000);
    expect(bands.map((b) => b.toString()),
        ['400-449 noSignal', '450-499 leadOff', '600-649 noSignal', '950-999 noSignal']);
    expect(bands.where((b) => b.kind == BandKind.noSignal), hasLength(3));
    expect(bands.where((b) => b.kind == BandKind.leadOff), hasLength(1));

    expect(_lines(d, 0, 625), [(0, 399), (450, 599)]);
    expect(_lines(d, 625, 1000), [(650, 949)]);
    expect(EcgScale.bands(d, 0, 625).map((b) => b.toString()),
        ['400-449 noSignal', '450-499 leadOff', '600-624 noSignal']);
    expect(EcgScale.bands(d, 625, 1000).map((b) => b.toString()),
        ['625-649 noSignal', '950-999 noSignal']);

    const pt = 72 / 25.4; // points per mm
    double bandPt(int samples, double mmPerSec) => samples / 250 * mmPerSec * pt;
    final labels = {
      'No signal': 39.48,
      'Lead off': 35.76,
      'لا توجد إشارة': 54.36,
      'القطب مفصول': 46.92,
    };
    for (final MapEntry(:key, :value) in labels.entries) {
      final need = EcgScale.labelWidth(key, 6);
      expect(need, closeTo(value, 1e-9), reason: key);
      expect(bandPt(50, 25), lessThan(need), reason: key);
      expect(bandPt(50, 50), lessThan(need), reason: key);
      expect(bandPt(250, 25), greaterThanOrEqualTo(need), reason: key);
    }
    expect(bandPt(50, 25), closeTo(14.17, 0.01));
    expect(bandPt(50, 50), closeTo(28.35, 0.01));
    expect(bandPt(250, 25), closeTo(70.87, 0.01));
  });

  test('V5 EcgScale leaves missing samples out', () {
    // Expected (before the first run): the baseline of the whole fixture
    // and of each screen row is the median of its present samples only
    // (850, 550 and 300 of them), computed here from the counts table, and
    // a number (not NaN). At every gain, no cut run holds a missing
    // sample. The only samples past an edge are 500 (bottom) and 501
    // (top), 100 mV apart: every gain cuts them, so the chosen gain is the
    // smallest, 5 mm/mV, on the PDF's standard row (40 mm, 10 s), its
    // magnified row (50 mm, 5 s) and the screen's rows (30 mm, 2.5 s), with
    // 2 cut runs on each, [500 bottom] and [501 top]. Read as -32768 counts
    // (-50 mV), each gap would be cut too; it is not.
    // Result: as expected, first run (26 Dec 2026).
    final d = _fixture();
    final counts = _counts();
    double median(int from, int to) {
      final v = [
        for (var i = from; i < to; i++)
          if (counts[i] != null) counts[i]! * d.uvPerLsb / 1000,
      ]..sort();
      final n = v.length;
      return n.isOdd ? v[n ~/ 2] : (v[n ~/ 2 - 1] + v[n ~/ 2]) / 2;
    }

    for (final (from, to, present) in [(0, 1000, 850), (0, 625, 550), (625, 1000, 300)]) {
      expect([for (var i = from; i < to; i++) if (counts[i] != null) i], hasLength(present));
      final b = EcgScale.baseline(d, from, to);
      expect(b.isFinite, isTrue);
      expect(b, median(from, to), reason: '$from-$to');
    }

    for (final (perRow, rowMm, gains) in [
      (2500, RecordingPdf.standardRowMm, EcgScale.standardGains),
      (1250, RecordingPdf.magnifiedRowMm, EcgScale.magnifiedGains),
      (625, EcgPaper.rowMm, EcgScale.standardGains),
    ]) {
      for (final g in gains) {
        for (final (from, to) in EcgScale.rows(1000, perRow)) {
          for (final r in EcgScale.cutRuns(
              data: d, from: from, to: to, baselineMv: EcgScale.baseline(d, from, to), mmPerMv: g, rowMm: rowMm)) {
            for (var k = r.first; k <= r.last; k++) {
              expect(d.isMissing(k), isFalse, reason: 'gain $g, sample $k');
            }
          }
        }
      }
      final gain = EcgScale.chooseGain(data: d, perRow: perRow, rowMm: rowMm, gains: gains);
      expect(gain, 5, reason: 'rows of $perRow');
      expect(EcgScale.cutCount(data: d, perRow: perRow, mmPerMv: gain, rowMm: rowMm), 2,
          reason: 'rows of $perRow');
      final runs = [
        for (final (from, to) in EcgScale.rows(1000, perRow))
          ...EcgScale.cutRuns(
              data: d, from: from, to: to, baselineMv: EcgScale.baseline(d, from, to), mmPerMv: gain, rowMm: rowMm),
      ];
      expect([for (final r in runs) (r.first, r.last, r.edge)],
          [(500, 500, RowEdge.bottom), (501, 501, RowEdge.top)]);
    }
    expect(EcgPaper.gainOf(d), 5);
  });

  group('V6 where recordings are listed', () {
    // One manual recording (1 h ago, 30 s), one alert strip (2 h ago, 60 s,
    // VF/VT) and one example strip (3 h ago, 10 s, PVC), of patient p1.
    late FakeFirebaseFirestore db;
    late HistoryRepository repo;
    final now = DateTime.now();

    Future<void> add(String id, String kind, Duration ago, int seconds, [Map<String, Object?> more = const {}]) =>
        db.doc('users/p1/recordings/$id').set({
          'kind': kind,
          'startedAt': Timestamp.fromDate(now.subtract(ago)),
          'durationSec': seconds,
          'storagePath': 'patients/p1/recordings/$id.ecg',
          'avgHr': null,
          'saved': false,
          ...more,
        });

    setUp(() async {
      db = FakeFirebaseFirestore();
      repo = HistoryRepository(db: db);
      await add('manual1', 'manual', const Duration(hours: 1), 30);
      await add('event1', 'event', const Duration(hours: 2), 60,
          {'eventId': 'e' * 32, 'resultCode': 'VF/VT', 'resultTier': 'emergent', 'complete': true, 'missingSamples': 0});
      await add('example1', 'example', const Duration(hours: 3), 10,
          {'sessionId': 's' * 32, 'exampleKind': 'PVC', 'complete': true, 'missingSamples': 0});
    });

    test('History, Monitor and the caregiver: no example strip', () async {
      // Expected (before the first run): History's stream (this month):
      // manual1, event1; Monitor's (latestManual): manual1; the caregiver's
      // patient screen (latestForCaregiver): manual1, event1. The example
      // is in none. The alert strip reads eventId, resultCode VF/VT,
      // resultTier emergent.
      // Result: as expected, first run (26 Dec 2026).
      final history = await repo.watch(ReportPeriod.of(ReportRange.month), uid: 'p1').first;
      expect(history.map((r) => r.id), ['manual1', 'event1']);
      expect((await repo.latestManual(uid: 'p1').first).map((r) => r.id), ['manual1']);
      expect((await repo.latestForCaregiver('p1').first).map((r) => r.id), ['manual1', 'event1']);
      final strip = history[1];
      expect((strip.eventId, strip.resultCode, strip.resultTier), ('e' * 32, 'VF/VT', 'emergent'));
    });

    test('Monitor looks through the newest 50', () async {
      // Expected (before the first run): with 49 alert strips newer than
      // manual1, it is the 50th newest and latestManual finds it; with one
      // more (50 newer, manual1 the 51st), it finds nothing.
      // Result: as expected, first run (26 Dec 2026).
      for (var i = 0; i < 49; i++) {
        await add('s$i', 'event', Duration(minutes: i + 1), 60);
      }
      expect((await repo.latestManual(uid: 'p1').first).map((r) => r.id), ['manual1']);
      await add('s49', 'event', const Duration(minutes: 55), 60);
      expect(await repo.latestManual(uid: 'p1').first, isEmpty);
    });

    testWidgets('the History screen shows two rows, the alert by name', (w) async {
      // Expected (before the first run), in Arabic: two RecordingTile; the
      // manual row reads '30 ثانية'; the alert row '60 ثانية · قراءة خطيرة
      // في نبض القلب' (VF/VT, AlertStrings); nothing reads '10 ثانية'.
      // Result: as expected, first run (26 Dec 2026).
      await w.pumpWidget(MaterialApp(
        home: HistoryScreen(isArabic: true, fullName: 'Test', patientId: 'p1', repository: repo),
      ));
      for (var i = 0; i < 5; i++) {
        await w.pump(const Duration(milliseconds: 100));
      }
      expect(find.byType(RecordingTile), findsNWidgets(2));
      expect(find.text('30 ثانية'), findsOneWidget);
      expect(find.text('60 ثانية · قراءة خطيرة في نبض القلب'), findsOneWidget);
      expect(find.textContaining('10 ثانية'), findsNothing);
    });
  });

  testWidgets('the recording screen fits 360 px with text at 1.3', (w) async {
    // Expected (before the first run): RecordingScreen of an alert strip
    // (22:05 Riyadh, 72 bpm, no HRV, 60 s) on a 360 x 740 screen with the
    // text scaled 1.3, in Arabic and in English: no overflow, so no
    // exception from the layout; the four facts are there, the time read
    // whole ('10:05 م' / '10:05 PM'), with its labels (الوقت, متوسط
    // النبض, HRV, المدة / Time, Avg HR, HRV, Duration). The time value
    // wraps onto at most 2 lines instead of getting smaller (softWrap,
    // maxLines 2).
    // Result: first run (26 Dec 2026): the layout as expected (no
    // exception, the time and the four labels found); then the test's own
    // last check stopped on a type error, reading the time as a Text where
    // the finder gives its RichText. That line now reads RichText, the
    // same check. Second run: as expected.
    w.view.physicalSize = const Size(360, 740);
    w.view.devicePixelRatio = 1;
    addTearDown(w.view.reset);
    final rec = Recording(
      id: 'r1',
      startedAt: DateTime.utc(2026, 12, 25, 19, 5),
      durationSec: 60,
      storagePath: 'patients/p1/recordings/r1.ecg',
      avgHr: 72,
      saved: false,
      kind: 'event',
      deviceSerial: null,
      resultCode: 'VF/VT',
      resultTier: 'emergent',
    );
    for (final ar in [true, false]) {
      await w.pumpWidget(MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(textScaler: const TextScaler.linear(1.3)),
          child: Directionality(textDirection: ar ? TextDirection.rtl : TextDirection.ltr, child: child!),
        ),
        home: RecordingScreen(
          recording: rec,
          isArabic: ar,
          fullName: 'Test',
          repository: HistoryRepository(db: FakeFirebaseFirestore()),
          readOnly: true,
        ),
      ));
      for (var i = 0; i < 5; i++) {
        await w.pump(const Duration(milliseconds: 100));
      }
      expect(w.takeException(), isNull, reason: ar ? 'ar' : 'en');
      expect(find.text(ar ? '10:05 م' : '10:05 PM', findRichText: true), findsOneWidget);
      for (final label in ar ? ['الوقت', 'متوسط النبض', 'HRV', 'المدة'] : ['Time', 'Avg HR', 'HRV', 'Duration']) {
        expect(find.text(label), findsOneWidget, reason: label);
      }
      final time = w.widget<RichText>(find.text(ar ? '10:05 م' : '10:05 PM', findRichText: true));
      expect((time.softWrap, time.maxLines), (true, 2));
    }
  });

  test('V8 the PDF of a strip, in Arabic and English', () async {
    // Expected (before the first run): for the fixture as an alert strip
    // (VF/VT, emergent) and as an example strip (PVC), in Arabic and in
    // English: the PDF builds (starts %PDF) with 2 pages (one 10 s
    // standard row, one 5 s magnified row). Titles, in reading order:
    //   alert, ar   'تخطيط القلب وقت التنبيه:', 'قراءة خطيرة في نبض القلب', ltr '(VF/VT)'
    //   alert, en   'ECG at the alert:', 'Dangerous heart reading', ltr '(VF/VT)'
    //   example, ar 'مقطع نموذجي:', ltr 'PVC'
    //   example, en 'Example strip:', ltr 'PVC'
    // A manual recording's title stays 'تسجيل تخطيط القلب' / 'ECG recording'.
    // The band line is there, with both its parts (no signal, lead off);
    // for a version 1 recording there is none.
    // Result: as expected, first run (26 Dec 2026).
    final d = _fixture();
    final out = Platform.environment['MUNJI_PDF_OUT'];
    final event = _recording('event', resultCode: 'VF/VT', resultTier: 'emergent');
    final example = _recording('example', exampleKind: 'PVC');
    final titles = {
      (event, true): ['تخطيط القلب وقت التنبيه:', 'قراءة خطيرة في نبض القلب', 'ltr((VF/VT))'],
      (event, false): ['ECG at the alert:', 'Dangerous heart reading', 'ltr((VF/VT))'],
      (example, true): ['مقطع نموذجي:', 'ltr(PVC)'],
      (example, false): ['Example strip:', 'ltr(PVC)'],
    };
    for (final MapEntry(key: (rec, arabic), :value) in titles.entries) {
      expect(RecordingPdf.titlePieces(recording: rec, arabic: arabic).map((p) => p.toString()), value);
      final line = RecordingPdf.bandLine(d, arabic: arabic)!;
      expect(line, contains(arabic ? 'لا توجد إشارة' : 'no signal'));
      expect(line, contains(arabic ? 'القطب مفصول' : 'a lead was off'));
      final bytes = await RecordingPdf.build(recording: rec, data: d, patientName: 'Test', arabic: arabic);
      expect(String.fromCharCodes(bytes.sublist(0, 4)), '%PDF');
      final pages = RegExp(r'/Type\s*/Page[^s]').allMatches(String.fromCharCodes(bytes)).length;
      expect(pages, 2);
      if (out != null) {
        File('$out/strip_${rec.kind}_${arabic ? 'ar' : 'en'}.pdf').writeAsBytesSync(bytes);
      }
    }
    final manual = _recording('manual');
    expect(RecordingPdf.titlePieces(recording: manual, arabic: true).map((p) => p.text), ['تسجيل تخطيط القلب']);
    expect(RecordingPdf.titlePieces(recording: manual, arabic: false).map((p) => p.text), ['ECG recording']);
    final v1 = EcgRecordingData(
      startedAt: DateTime.utc(2026, 12, 25),
      sampleRateHz: 250,
      uvPerLsb: 1.0,
      samples: Int16List(7500),
    );
    expect(RecordingPdf.bandLine(v1, arabic: true), isNull);
    expect(RecordingPdf.bandLine(v1, arabic: false), isNull);
  });
}
