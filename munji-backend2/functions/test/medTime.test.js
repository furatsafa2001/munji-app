/**
 * Which doses are missed, on the patient's own clock (dec27, part 3).
 *
 *   cd munji-backend2/functions && npm test
 *
 * Above each test: what it should do, written before the first run. Below
 * the expectation: what the run gave.
 */
const t = require('../src/medTime');

const P = 'p_patient';
// Saturday 26 Dec 2026. 08:00 in Riyadh is 05:00 UTC.
const at = (h, mi) => Date.UTC(2026, 11, 26, h - 3, mi);
const alarm = (over = {}) => ({
  patientId: P, medKey: 'aspirin100mg', timeLocal: '08:00',
  repeatDays: [0, 1, 2, 3, 4, 5, 6], enabled: true,
  updatedAt: Date.UTC(2026, 10, 1), ...over
});

// Expected: the decisions are 30, 150 and 90.
// Result: passed on the first run.
test('the team decisions are in one place', () => {
  expect(t.MED_RULES).toEqual({ missedAfterMin: 30, tooLateMin: 150, keepDays: 90 });
});

// Expected: at 08:31 the 08:00 dose is due, with the id on the patient's
// clock and its time 05:00 UTC.
// Result: passed on the first run.
test('an 08:00 dose is missed at 08:31', () => {
  expect(t.dueDoses(alarm(), 'Asia/Riyadh', at(8, 31))).toEqual([
    { doseId: `${P}_aspirin100mg_20261226_0800`, scheduledMs: Date.UTC(2026, 11, 26, 5, 0) }
  ]);
});

// M4: checked at 08:29, then at 10:31 → nothing, nothing. 10:30 itself is
// the first minute that is too late (150 minutes).
// Expected: [], [], [] and at 10:29 still one.
// Result: passed on the first run.
test('M4: not yet at 08:29, too late from 10:30', () => {
  expect(t.dueDoses(alarm(), 'Asia/Riyadh', at(8, 29))).toEqual([]);
  expect(t.dueDoses(alarm(), 'Asia/Riyadh', at(10, 31))).toEqual([]);
  expect(t.dueDoses(alarm(), 'Asia/Riyadh', at(10, 30))).toEqual([]);
  expect(t.dueDoses(alarm(), 'Asia/Riyadh', at(10, 29))).toHaveLength(1);
});

// M5: the medicine was edited at 08:20 → the 08:00 dose does not count.
// Edited at 07:59 → it does.
// Expected: [] then one dose.
// Result: passed on the first run.
test('M5: a dose from before the last edit does not count', () => {
  expect(t.dueDoses(alarm({ updatedAt: at(8, 20) }), 'Asia/Riyadh', at(8, 31))).toEqual([]);
  expect(t.dueDoses(alarm({ updatedAt: at(7, 59) }), 'Asia/Riyadh', at(8, 31))).toHaveLength(1);
  // a Firestore Timestamp is read too
  const ts = { toMillis: () => at(8, 20) };
  expect(t.dueDoses(alarm({ updatedAt: ts }), 'Asia/Riyadh', at(8, 31))).toEqual([]);
});

// M6: repeatDays without today (Saturday is 6), or enabled false → nothing.
// Expected: [], [], and with only 6 one dose.
// Result: passed on the first run.
test('M6: not today, or switched off', () => {
  expect(t.dueDoses(alarm({ repeatDays: [0, 1, 2, 3, 4, 5] }), 'Asia/Riyadh', at(8, 31))).toEqual([]);
  expect(t.dueDoses(alarm({ enabled: false }), 'Asia/Riyadh', at(8, 31))).toEqual([]);
  expect(t.dueDoses(alarm({ repeatDays: [6] }), 'Asia/Riyadh', at(8, 31))).toHaveLength(1);
});

// M7: Asia/Dubai and an 08:00 dose → due at 04:00 UTC. So at 04:31 UTC it is
// missed, and at 05:31 UTC (08:31 in Riyadh) it is already 91 minutes late.
// Expected: scheduledMs 04:00 UTC, and the same id.
// Result: passed on the first run.
test('M7: Dubai 08:00 is 04:00 UTC', () => {
  const [d] = t.dueDoses(alarm(), 'Asia/Dubai', Date.UTC(2026, 11, 26, 4, 31));
  expect(d).toEqual({ doseId: `${P}_aspirin100mg_20261226_0800`, scheduledMs: Date.UTC(2026, 11, 26, 4, 0) });
  expect(t.dueDoses(alarm(), 'Asia/Dubai', Date.UTC(2026, 11, 26, 4, 29))).toEqual([]);
});

// Expected: a 23:30 dose is still told at 00:10 the next day, under the day
// it was due (yesterday's id).
// Result: passed on the first run.
test('a dose late in the evening is told after midnight', () => {
  const now = Date.UTC(2026, 11, 26, 21, 10); // 00:10 on the 27th in Riyadh
  expect(t.dueDoses(alarm({ timeLocal: '23:30' }), 'Asia/Riyadh', now)).toEqual([
    { doseId: `${P}_aspirin100mg_20261226_2330`, scheduledMs: Date.UTC(2026, 11, 26, 20, 30) }
  ]);
});

// Expected: a zone with daylight saving uses that day's offset. 8 March
// 2026 (US clocks go forward): 08:00 in New York is 12:00 UTC, the day
// before 13:00 UTC.
// Result: passed on the first run.
test('daylight saving: the offset of that day', () => {
  expect(t.localToUtc(2026, 3, 8, 8, 0, 'America/New_York')).toBe(Date.UTC(2026, 2, 8, 12, 0));
  expect(t.localToUtc(2026, 3, 7, 8, 0, 'America/New_York')).toBe(Date.UTC(2026, 2, 7, 13, 0));
  expect(t.localToUtc(2026, 12, 26, 8, 0, 'Asia/Riyadh')).toBe(Date.UTC(2026, 11, 26, 5, 0));
});

// Expected: a time that is not a time, or a broken document → nothing.
// Result: passed on the first run.
test('a bad time or document gives nothing', () => {
  expect(t.parseTime('29:00')).toBeNull();
  expect(t.parseTime('8:00')).toBeNull();
  expect(t.parseTime('08:05')).toEqual({ h: 8, mi: 5 });
  expect(t.dueDoses(alarm({ timeLocal: '29:00' }), 'Asia/Riyadh', at(8, 31))).toEqual([]);
  expect(t.dueDoses(alarm({ repeatDays: 'all' }), 'Asia/Riyadh', at(8, 31))).toEqual([]);
  expect(t.dueDoses(null, 'Asia/Riyadh', at(8, 31))).toEqual([]);
});

// Expected: known zones are valid; a bare offset, empty, 65 characters, or a
// number are not.
// Result: passed on the first run.
test('zones', () => {
  expect(t.validZone('Asia/Riyadh')).toBe(true);
  expect(t.validZone('Asia/Dubai')).toBe(true);
  expect(t.validZone('Mars/Base')).toBe(false);
  expect(t.validZone('')).toBe(false);
  expect(t.validZone('A'.repeat(65))).toBe(false);
  expect(t.validZone(3)).toBe(false);
});

// Expected: the record is kept 90 days to the millisecond.
// Result: passed on the first run.
test('expireAt is the time + 90 days', () => {
  const s = Date.UTC(2026, 11, 26, 5, 0);
  expect(t.expireAtMs(s)).toBe(s + 90 * 24 * 3600 * 1000);
});
