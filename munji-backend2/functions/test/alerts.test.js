/**
 * The alert functions' checks, without Firestore. The transactions are in
 * alerts.emu.test.js.
 */
const alerts = require('../src/alerts');

const ID = '0123456789abcdef0123456789abcdef';
const T0 = Date.UTC(2026, 11, 24, 9, 0, 0);
const Timestamp = { fromMillis: (ms) => ({ toMillis: () => ms }) };

const raise = (over = {}) => ({
  eventId: ID, kind: 'AF/AFL', tier: 'urgent', caregiver: 'now', source: 'ai',
  detectedAt: T0, modelVersion: 'munji-ai-4da96f1', hrAtEvent: 132, ...over
});

const rejects = (data, message) => {
  expect(() => alerts.parseRaise(data)).toThrow(expect.objectContaining({ code: 'invalid-argument', message }));
};

// ── the kinds table ──

// Expected: 16 kinds; only emergent, urgent and tech; sos is emergent;
// poor_signal and small_signal are not there.
// Result: passed on the first run (24 December 2026).
test('the kinds table', () => {
  const k = alerts.KINDS;
  expect(Object.keys(k)).toHaveLength(16);
  expect(new Set(Object.values(k))).toEqual(new Set(['emergent', 'urgent', 'tech']));
  expect(k.sos).toBe('emergent');
  expect(k).not.toHaveProperty('poor_signal');
  expect(k).not.toHaveProperty('small_signal');
  expect(k['VF/VT']).toBe('emergent');
  expect(k['AF/AFL']).toBe('urgent');
  expect(k.check_patch).toBe('tech');
});

// ── A9 (the shape part): what alert_raise refuses ──

// Expected: invalid-argument for an upper-case id, a 31-character id, an
// unknown kind, poor_signal, small_signal, and a detectedAt that is not
// whole milliseconds.
// Result: passed on the first run (24 December 2026).
test('A9: ids, kinds and times it refuses', () => {
  rejects(raise({ eventId: ID.toUpperCase() }), 'bad-event-id');
  rejects(raise({ eventId: ID.slice(1) }), 'bad-event-id');
  rejects(raise({ eventId: undefined }), 'bad-event-id');
  rejects(raise({ kind: 'NSVT' }), 'bad-kind');
  rejects(raise({ kind: 'poor_signal' }), 'bad-kind');
  rejects(raise({ kind: 'small_signal' }), 'bad-kind');
  rejects(raise({ kind: 'toString' }), 'bad-kind');
  rejects(raise({ detectedAt: String(T0) }), 'bad-detected-at');
  rejects(raise({ detectedAt: T0 + 0.5 }), 'bad-detected-at');
  rejects(null, 'bad-event-id');
});

// Expected: a wrong modelVersion becomes null and is noted; hrAtEvent
// outside 20 to 300, or not a number, becomes null; the tier is the table's.
// Result: passed on the first run (24 December 2026).
test('A9: what it corrects instead of refusing', () => {
  const p = alerts.parseRaise(raise({ modelVersion: 'bad version!', hrAtEvent: 400, tier: 'emergent' }));
  expect(p.modelVersion).toBeNull();
  expect(p.notes.noModelVersion).toBe(true);
  expect(p.hrAtEvent).toBeNull();
  expect(p.tier).toBe('urgent');
  expect(p.notes.tierDiffers).toBe(true);

  expect(alerts.parseRaise(raise({ modelVersion: undefined })).modelVersion).toBeNull();
  expect(alerts.parseRaise(raise({ hrAtEvent: 19.9 })).hrAtEvent).toBeNull();
  expect(alerts.parseRaise(raise({ hrAtEvent: '132' })).hrAtEvent).toBeNull();
  expect(alerts.parseRaise(raise({ hrAtEvent: 20 })).hrAtEvent).toBe(20);
  expect(alerts.parseRaise(raise({ hrAtEvent: 300 })).hrAtEvent).toBe(300);
  expect(alerts.parseRaise(raise()).notes.tierDiffers).toBe(false);
});

// Expected: emergent and tech are always 'now'; urgent keeps
// ask_patient_first and becomes 'now' for anything unknown; sos has source
// 'sos' and no modelVersion; every other kind has source 'ai'.
// Result: passed on the first run (24 December 2026).
test('flow and source', () => {
  const flow = (kind, caregiver) => alerts.parseRaise(raise({ kind, caregiver })).flow;
  expect(flow('VF/VT', 'ask_patient_first')).toBe('now');
  expect(flow('check_patch', 'ask_patient_first')).toBe('now');
  expect(flow('AF/AFL', 'ask_patient_first')).toBe('ask_patient_first');
  expect(flow('AF/AFL', 'now')).toBe('now');
  expect(flow('AF/AFL', 'later')).toBe('now');
  expect(flow('AF/AFL', undefined)).toBe('now');

  const sos = alerts.parseRaise({ eventId: ID, kind: 'sos', tier: 'emergent', caregiver: 'now', source: 'sos', detectedAt: T0, modelVersion: 'x' });
  expect(sos).toMatchObject({ source: 'sos', modelVersion: null, tier: 'emergent', flow: 'now', hrAtEvent: null });
  expect(sos.notes.noModelVersion).toBe(false);
  expect(alerts.parseRaise(raise({ source: 'sos' })).source).toBe('ai');
});

// ── first state (A7's table, without Firestore) ──

// Expected: emergent and urgent-now 'sent' with sentAt; urgent asking
// 'asking_patient' with patient.askedAt and no sentAt; tech 'notified' with
// closedAt. All with sends {0, null, 0} and ack, ambulance, stripId,
// closeReason null.
// Result: passed on the first run (24 December 2026).
test('the first state of each kind of alert', () => {
  const doc = (over) => alerts.newAlert(alerts.parseRaise(raise(over)), T0, Timestamp);
  const at = (t) => (t ? t.toMillis() : t);

  const e = doc({ kind: 'VF/VT' });
  expect([e.status, at(e.sentAt), e.patient, e.closedAt]).toEqual(['sent', T0, null, null]);
  const ask = doc({ caregiver: 'ask_patient_first' });
  expect([ask.status, ask.sentAt, at(ask.patient.askedAt), ask.patient.answer]).toEqual(['asking_patient', null, T0, null]);
  const now = doc({ caregiver: 'now' });
  expect([now.status, at(now.sentAt)]).toEqual(['sent', T0]);
  const tech = doc({ kind: 'check_patch' });
  expect([tech.status, at(tech.closedAt), tech.sentAt, tech.closeReason]).toEqual(['notified', T0, null, null]);

  for (const d of [e, ask, now, tech]) {
    expect(d.sends).toEqual({ count: 0, lastAt: null, sms: 0 });
    expect([d.ack, d.ambulance, d.stripId, d.closeReason]).toEqual([null, null, null, null]);
    expect(at(d.createdAt)).toBe(T0);
    expect(at(d.detectedAt)).toBe(T0);
  }
});

// ── A11 (the shape part): the reply ──

// Expected: exactly status, closeReason, ack and ambulance; `at` a number
// of milliseconds; ack and ambulance null when absent.
// Result: passed on the first run (24 December 2026).
test('A11: the reply carries four keys and times in ms', () => {
  const ts = Timestamp.fromMillis(T0);
  const r = alerts.reply({
    status: 'closed', closeReason: 'handled', kind: 'VF/VT', hrAtEvent: 190,
    ack: { by: 'c1', byName: 'Alpha', at: ts },
    ambulance: { answer: 'yes', by: 'c2', byName: 'Beta', at: ts }
  });
  expect(Object.keys(r).sort()).toEqual(['ack', 'ambulance', 'closeReason', 'status']);
  expect(r.ack).toEqual({ by: 'c1', byName: 'Alpha', at: T0 });
  expect(r.ambulance).toEqual({ answer: 'yes', by: 'c2', byName: 'Beta', at: T0 });
  expect(alerts.reply({ status: 'sent', closeReason: null, ack: null, ambulance: null }))
    .toEqual({ status: 'sent', closeReason: null, ack: null, ambulance: null });
});

// ── the caregivers' changes ──

// Expected: ack only on sent or asking_patient with no ack yet, closing
// 'handled' if the ambulance was already called; the ambulance answer
// only once and not on a closed alert, closing on 'yes' when acknowledged.
// Result: passed on the first run (24 December 2026).
test('ack and ambulance changes', () => {
  const now = Timestamp.fromMillis(T0);
  const who = { by: 'c1', byName: 'Alpha', at: now };
  expect(alerts.ackChange({ status: 'sent' }, who, now)).toEqual({ ack: who, status: 'acknowledged' });
  expect(alerts.ackChange({ status: 'asking_patient' }, who, now).status).toBe('acknowledged');
  expect(alerts.ackChange({ status: 'sent', ambulance: { answer: 'yes' } }, who, now))
    .toEqual({ ack: who, status: 'closed', closeReason: 'handled', closedAt: now });
  expect(alerts.ackChange({ status: 'acknowledged', ack: who }, who, now)).toBeNull();
  expect(alerts.ackChange({ status: 'closed' }, who, now)).toBeNull();
  expect(alerts.ackChange({ status: 'patient_ok' }, who, now)).toBeNull();
  expect(alerts.ackChange({ status: 'notified', tier: 'tech' }, who, now)).toBeNull();

  expect(alerts.ambulanceChange({ status: 'acknowledged' }, who, now, 'yes'))
    .toEqual({ ambulance: { answer: 'yes', ...who }, status: 'closed', closeReason: 'handled', closedAt: now });
  expect(alerts.ambulanceChange({ status: 'acknowledged' }, who, now, 'no')).toEqual({ ambulance: { answer: 'no', ...who } });
  expect(alerts.ambulanceChange({ status: 'sent' }, who, now, 'yes')).toEqual({ ambulance: { answer: 'yes', ...who } });
  expect(alerts.ambulanceChange({ status: 'sent', ambulance: { answer: 'no' } }, who, now, 'yes')).toBeNull();
  expect(alerts.ambulanceChange({ status: 'closed' }, who, now, 'yes')).toBeNull();
});

// Expected: the first name only; '' when there is none.
// Result: passed on the first run (24 December 2026).
test('byName is the first name', () => {
  expect(alerts.firstName({ fullName: '  Alpha  One Two ' })).toBe('Alpha');
  expect(alerts.firstName({ fullName: '' })).toBe('');
  expect(alerts.firstName(undefined)).toBe('');
});

// Task 10, part 3. Expected: as firstNameOf in the app, a name written as
// two words stays whole ("عبد الله", "أبو بكر", "أم سعد"); any other first
// word is the first name alone.
// Result: passed on the first run (26 December 2026).
test('byName keeps the names written as two words', () => {
  expect(alerts.firstName({ fullName: 'عبد الله سالم' })).toBe('عبد الله');
  expect(alerts.firstName({ fullName: 'أبو بكر' })).toBe('أبو بكر');
  expect(alerts.firstName({ fullName: 'ام سعد علي' })).toBe('ام سعد');
  expect(alerts.firstName({ fullName: 'عبد' })).toBe('عبد');
  expect(alerts.firstName({ fullName: 'عبدالله سالم' })).toBe('عبدالله');
});
