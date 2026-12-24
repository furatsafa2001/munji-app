import 'package:fake_cloud_firestore/fake_cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:munji_app/services/med_alarms.dart';

const _patient = 'patient1';
const _caregiver = 'caregiver1';

MedDraft _draft(String name,
        {String dose = '', String time = '08:00', List<int> days = MedAlarm.allDays}) =>
    MedDraft(medName: name, dose: dose, timeLocal: time, repeatDays: days);

void main() {
  group('medKey, as munji-backend2/src/alarms.js', () {
    test('case and spaces do not matter', () {
      for (final n in ['Aspirin 100 mg', 'aspirin 100mg', 'ASPIRIN  100 MG', '  aspirin-100mg. ']) {
        expect(medKey(n), 'aspirin100mg', reason: n);
      }
    });

    test('Arabic letter variants and diacritics fold', () {
      expect(medKey('أسبرين'), 'اسبرين');
      expect(medKey('إسبرين'), 'اسبرين');
      expect(medKey('آسبرين'), 'اسبرين');
      expect(medKey('حبة'), 'حبه');
      expect(medKey('مستشفى'), 'مستشفي');
      expect(medKey('أَسْبِرِين ١٠٠'), 'اسبرين١٠٠');
    });

    test('nothing usable gives an empty key', () {
      expect(medKey(' - 💊 '), '');
    });
  });

  group('MedAlarm', () {
    test('odd data does not throw', () {
      final a = MedAlarm.fromMap('x', {
        'medName': 5,
        'timeLocal': '29:00',
        'repeatDays': [6, 0, 0, 9, 'a', 2],
      });
      expect(a.medName, '');
      expect(a.time, isNull);
      expect(a.repeatDays, [0, 2, 6]);
      expect(a.enabled, isFalse);
    });
  });

  group('repository', () {
    late FakeFirebaseFirestore db;
    late MedAlarmRepository repo;
    setUp(() {
      db = FakeFirebaseFirestore();
      repo = MedAlarmRepository(db: db);
    });

    Future<AddMedResult> add(String name, {String uid = _patient, String time = '08:00'}) =>
        repo.add(
          patientId: _patient,
          uid: uid,
          role: uid == _patient ? 'patient' : 'caregiver',
          draft: _draft(name, dose: ' 1 tablet ', time: time),
        );

    Future<Map<String, dynamic>> stored(String key) async =>
        (await db.doc('medAlarms/${_patient}_$key').get()).data()!;

    test('adds with the fields of alarms.js', () async {
      final r = await add(' Aspirin 100 mg ');
      expect(r, isA<MedAdded>());
      expect(r.alarm.id, '${_patient}_aspirin100mg');
      final d = await stored('aspirin100mg');
      expect(d.remove('updatedAt'), isNotNull);
      expect(d, {
        'patientId': _patient,
        'medKey': 'aspirin100mg',
        'medName': 'Aspirin 100 mg',
        'dose': '1 tablet',
        'timeLocal': '08:00',
        'repeatDays': [0, 1, 2, 3, 4, 5, 6],
        'enabled': true,
        'createdBy': _patient,
        'createdByRole': 'patient',
        'updatedBy': _patient,
      });
    });

    test('a duplicate returns the existing one and writes nothing', () async {
      await add('Aspirin 100 mg');
      final before = await stored('aspirin100mg');
      // the same person, whom the rules would let overwrite it, and another
      for (final uid in [_patient, _caregiver]) {
        final r = await add('aspirin 100mg', uid: uid, time: '21:00');
        expect(r, isA<MedDuplicate>());
        expect(r.alarm.medName, 'Aspirin 100 mg');
        expect(r.alarm.timeLocal, '08:00');
      }
      expect(await stored('aspirin100mg'), before);
      expect((await db.collection('medAlarms').get()).size, 1);
    });

    test('a name with no letters is refused before any write', () async {
      expect(() => add('💊'), throwsArgumentError);
      expect((await db.collection('medAlarms').get()).size, 0);
    });

    test('an edit leaves patientId, medKey and createdBy alone', () async {
      final a = (await add('Aspirin 100 mg')).alarm;
      await repo.edit(a,
          uid: _caregiver, draft: _draft('ASPIRIN 100mg', time: '21:30', days: [0, 3]));
      final d = await stored('aspirin100mg');
      expect(d['medName'], 'ASPIRIN 100mg');
      expect(d['timeLocal'], '21:30');
      expect(d['repeatDays'], [0, 3]);
      expect(d['updatedBy'], _caregiver);
      expect([d['patientId'], d['medKey'], d['createdBy'], d['createdByRole']],
          [_patient, 'aspirin100mg', _patient, 'patient']);
    });

    test('an edit cannot turn it into another medicine', () async {
      final a = (await add('Aspirin 100 mg')).alarm;
      expect(() => repo.edit(a, uid: _patient, draft: _draft('Aspirin 81 mg')),
          throwsArgumentError);
    });

    test('watch: this patient only, by time; switch and delete show up', () async {
      await add('B', time: '21:00');
      await add('A', time: '08:00');
      await repo.add(patientId: 'other', uid: 'other', role: 'patient', draft: _draft('C'));
      var list = await repo.watch(_patient).first;
      expect(list.map((a) => a.medName), ['A', 'B']);

      await repo.setEnabled(list.first, uid: _patient, enabled: false);
      await repo.delete(list.last);
      list = await repo.watch(_patient).first;
      expect(list.single.enabled, isFalse);
    });
  });
}
