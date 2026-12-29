/**
 * A medicine's times on the patient's own clock, and which doses are missed.
 * Pure: no Firestore, so all of it is tested directly (test/medTime.test.js).
 *
 * Node's Intl only, no time zone package. A time is turned into UTC by
 * asking Intl for the zone's offset twice, so a dose on a daylight-saving
 * day lands right too.
 */

/** The team's decisions, in one place. The app's "missed" (med_doses.dart,
 * missedAfter) is the same 30 minutes: change both or neither. */
const MED_RULES = Object.freeze({
  missedAfterMin: 30,   // not marked within 30 minutes of its time: missed
  tooLateMin: 150,      // after 150 minutes no push goes any more
  keepDays: 90          // a dose record is deleted (TTL) 90 days after its time
});

const DEFAULT_ZONE = 'Asia/Riyadh';
const MIN_MS = 60 * 1000;
const DAY_MS = 24 * 60 * MIN_MS;

const WEEKDAY = Object.freeze({ Sun: 0, Mon: 1, Tue: 2, Wed: 3, Thu: 4, Fri: 5, Sat: 6 });
const formats = new Map();

/** True for a zone Intl knows, e.g. "Asia/Dubai". */
function validZone(zone) {
  if (typeof zone !== 'string' || !zone || zone.length > 64) return false;
  try {
    new Intl.DateTimeFormat('en-US', { timeZone: zone });
    return true;
  } catch (e) {
    return false;
  }
}

function format(zone) {
  let f = formats.get(zone);
  if (!f) {
    f = new Intl.DateTimeFormat('en-US', {
      timeZone: zone, hourCycle: 'h23', weekday: 'short',
      year: 'numeric', month: 'numeric', day: 'numeric', hour: 'numeric', minute: 'numeric'
    });
    formats.set(zone, f);
  }
  return f;
}

/** The wall clock in `zone` at `ms`: {y, m (1-12), d, h, mi, wd (0 = Sunday)}. */
function wallClock(ms, zone) {
  const p = {};
  for (const { type, value } of format(zone).formatToParts(new Date(ms))) p[type] = value;
  return {
    y: Number(p.year), m: Number(p.month), d: Number(p.day),
    h: Number(p.hour) % 24, mi: Number(p.minute), wd: WEEKDAY[p.weekday]
  };
}

/** How far `zone` is ahead of UTC at `ms`, in ms. */
function offsetAt(ms, zone) {
  const w = wallClock(ms, zone);
  const minute = ms - (((ms % MIN_MS) + MIN_MS) % MIN_MS);
  return Date.UTC(w.y, w.m - 1, w.d, w.h, w.mi) - minute;
}

/** The UTC ms of a wall clock time in `zone`. */
function localToUtc(y, m, d, h, mi, zone) {
  const guess = Date.UTC(y, m - 1, d, h, mi);
  const first = guess - offsetAt(guess, zone);
  return guess - offsetAt(first, zone);
}

/** "HH:mm" to {h, mi}, or null. The rules let "29:00" through. */
function parseTime(timeLocal) {
  const m = /^(\d{2}):(\d{2})$/.exec(typeof timeLocal === 'string' ? timeLocal : '');
  if (!m) return null;
  const h = Number(m[1]), mi = Number(m[2]);
  return h < 24 && mi < 60 ? { h, mi } : null;
}

const pad = (n, w = 2) => String(n).padStart(w, '0');

/** medDoses/{patientId}_{medKey}_{yyyyMMdd}_{HHmm}, on the patient's clock.
 * The app's doseIdOf (med_doses.dart) makes the same. */
function doseId(patientId, medKey, y, m, d, h, mi) {
  return `${patientId}_${medKey}_${y}${pad(m)}${pad(d)}_${pad(h)}${pad(mi)}`;
}

const millisOf = (t) => (t && typeof t.toMillis === 'function' ? t.toMillis()
  : t instanceof Date ? t.getTime() : typeof t === 'number' ? t : null);

/**
 * The doses of one medicine that are missed now and may still be told:
 * 30 ≤ minutes since its time < 150, on one of its days, and after the
 * medicine was last changed. `alarm` is a medAlarms document.
 * Returns [{doseId, scheduledMs}], at most two (today's and yesterday's).
 */
function dueDoses(alarm, zone, nowMs, rules = MED_RULES) {
  if (!alarm || alarm.enabled !== true) return [];
  const time = parseTime(alarm.timeLocal);
  if (!time || typeof alarm.patientId !== 'string' || typeof alarm.medKey !== 'string') return [];
  const days = new Set((Array.isArray(alarm.repeatDays) ? alarm.repeatDays : [])
    .filter((v) => Number.isInteger(v) && v >= 0 && v <= 6));
  const changedMs = millisOf(alarm.updatedAt);
  const today = wallClock(nowMs, zone);
  const out = [];
  // yesterday too: 150 minutes can reach back over midnight
  for (const back of [1, 0]) {
    const day = new Date(Date.UTC(today.y, today.m - 1, today.d - back));
    if (!days.has(day.getUTCDay())) continue;
    const y = day.getUTCFullYear(), m = day.getUTCMonth() + 1, d = day.getUTCDate();
    const scheduledMs = localToUtc(y, m, d, time.h, time.mi, zone);
    const late = nowMs - scheduledMs;
    if (late < rules.missedAfterMin * MIN_MS || late >= rules.tooLateMin * MIN_MS) continue;
    if (changedMs != null && scheduledMs <= changedMs) continue;
    out.push({ doseId: doseId(alarm.patientId, alarm.medKey, y, m, d, time.h, time.mi), scheduledMs });
  }
  return out;
}

/** When the record of a dose is deleted: its time + 90 days exactly, as the
 * rules check (duration.value(90, 'd')). */
const expireAtMs = (scheduledMs, rules = MED_RULES) => scheduledMs + rules.keepDays * DAY_MS;

module.exports = {
  MED_RULES,
  DEFAULT_ZONE,
  validZone,
  wallClock,
  offsetAt,
  localToUtc,
  parseTime,
  doseId,
  dueDoses,
  expireAtMs
};
