/**
 * The push texts and message, without Firestore (task 10, part 3). The
 * sending is in alertPush.emu.test.js.
 *
 * Above each test: what it should do, written before the first run. Below
 * the expectation: what the run gave.
 */
const push = require('../src/alertPush');

const ID = '0123456789abcdef0123456789abcdef';
const ts = (ms) => ({ toMillis: () => ms });
// 26 Dec 2026, 09:00 UTC = 12:00 noon in Riyadh.
const NOW = Date.UTC(2026, 11, 26, 9, 0, 0);
const alert = (over = {}) => ({ kind: 'VF/VT', tier: 'emergent', detectedAt: ts(NOW - 2 * 60000), ...over });

// ── P3 (the text part) ──

// Expected: Riyadh time (UTC+3), 12-hour with ص/م or AM/PM; "yesterday"
// and a date as in the app's SosStrings.when.
// Result: passed on the first run (26 December 2026).
test('P3: the time is Riyadh time', () => {
  expect(push.whenText(NOW, NOW, 'ar')).toBe('الساعة 12:00 م');
  expect(push.whenText(NOW, NOW, 'en')).toBe('at 12:00 PM');
  // 21:30 UTC on the 25th is 00:30 on the 26th in Riyadh: today.
  expect(push.whenText(Date.UTC(2026, 11, 25, 21, 30), NOW, 'en')).toBe('at 12:30 AM');
  // 20:59 UTC on the 25th is 23:59 on the 25th in Riyadh: yesterday.
  expect(push.whenText(Date.UTC(2026, 11, 25, 20, 59), NOW, 'ar')).toBe('أمس الساعة 11:59 م');
  expect(push.whenText(Date.UTC(2026, 11, 20, 6, 5), NOW, 'en')).toBe('on 20 Dec 2026 at 9:05 AM');
  expect(push.whenText(Date.UTC(2026, 11, 20, 6, 5), NOW, 'ar')).toBe('يوم 20 ديسمبر 2026 الساعة 9:05 ص');
});

// Expected: each notice in the caregiver's language, with the first name
// only (or "the patient"), the kind's text and the time; urgent and
// emergent titles differ.
// Result: passed on the first run (26 December 2026).
test('P3: the texts, in Arabic and English', () => {
  const t = (notice, a, name, lang) => push.pushText(notice, a, name, lang, NOW);
  expect(t('alert', alert(), 'Alpha', 'en')).toEqual({ title: 'Emergency alert: Alpha', body: 'Life-threatening heartbeat, at 11:58 AM' });
  expect(t('alert', alert(), 'Alpha', 'ar')).toEqual({ title: 'تنبيه طارئ: Alpha', body: 'نبض خطير يهدد الحياة، الساعة 11:58 ص' });
  expect(t('alert', alert({ kind: 'AF/AFL', tier: 'urgent' }), 'Alpha', 'en').title).toBe('Alert: Alpha');
  expect(t('resend', alert(), 'Alpha', 'en').body).toBe('Life-threatening heartbeat, at 11:58 AM. Nobody has taken it yet');
  expect(t('alert', alert({ kind: 'sos' }), '', 'en')).toEqual({ title: 'Emergency alert: the patient', body: 'Emergency button pressed, at 11:58 AM' });
  expect(t('alert', alert({ kind: 'sos' }), '', 'ar').title).toBe('تنبيه طارئ: المريض');
  expect(t('tech', alert({ kind: 'check_patch', tier: 'tech' }), 'Alpha', 'en')).toEqual({ title: 'Munji', body: "Check Alpha's patch, at 11:58 AM" });
  expect(t('patient_ok', alert({ kind: 'AF/AFL', tier: 'urgent' }), 'Alpha', 'en').title).toBe('Alpha says they are fine');
  expect(t('ambulance_ask', alert(), 'Alpha', 'ar')).toEqual({ title: 'هل اتصلت بالإسعاف؟', body: 'تنبيه Alpha، الساعة 11:58 ص' });
  expect(t('ambulance_remind', alert(), 'Alpha', 'en').body).toBe('If nobody has called an ambulance for Alpha, call 997. The alert came at 11:58 AM.');
});

// Expected: no text mentions a medicine, and every kind the server takes
// has a text in both languages.
// Result: passed on the first run (26 December 2026).
test('P3: every kind has a text, and no medicine advice', () => {
  const kinds = Object.keys(require('../src/alertKinds.json'));
  expect(Object.keys(push.TEXTS.kinds).sort()).toEqual(kinds.sort());
  const all = JSON.stringify(push.TEXTS);
  for (const word of ['دواء', 'أسبرين', 'اسبرين', 'medicine', 'aspirin', 'pill', 'حبة']) {
    expect(all.toLowerCase()).not.toContain(word);
  }
});

// Expected: the munji_alerts channel always; high priority for emergent and
// urgent alerts and their resends and ambulance pushes, normal for tech and
// patient_ok; data values all strings, with patientId and eventId.
// Result: passed on the first run (26 December 2026).
test('the message: channel, priority and data', () => {
  const text = { title: 't', body: 'b' };
  const high = push.pushMessage('alert', 'p1', ID, alert(), text);
  expect(high.android).toMatchObject({ priority: 'high', notification: { channelId: 'munji_alerts', priority: 'max', tag: ID } });
  expect(high.apns.headers['apns-priority']).toBe('10');
  expect(high.data).toEqual({ type: 'munji_alert', notice: 'alert', patientId: 'p1', eventId: ID, kind: 'VF/VT', tier: 'emergent' });
  expect(Object.values(high.data).every((v) => typeof v === 'string')).toBe(true);

  expect(push.pushMessage('ambulance_ask', 'p1', ID, alert({ tier: 'urgent', kind: 'AF/AFL' }), text).android.priority).toBe('high');
  const tech = push.pushMessage('tech', 'p1', ID, alert({ kind: 'check_patch', tier: 'tech' }), text);
  expect(tech.android).toMatchObject({ priority: 'normal', notification: { channelId: 'munji_alerts', priority: 'default' } });
  expect(push.pushMessage('patient_ok', 'p1', ID, alert({ tier: 'urgent' }), text).android.priority).toBe('normal');
});

// ── P2 (the pure part) ──

// Expected: the not-registered and invalid-argument tokens are dead, the
// others kept; but when every token fails with invalid-argument, the message
// is at fault and none is taken.
// Result: passed on the first run (26 December 2026).
test('P2: which tokens are dead', () => {
  const ok = { success: true };
  const err = (code) => ({ success: false, error: { code } });
  expect(push.deadTokens(['a', 'b', 'c', 'd'], [ok, err('messaging/registration-token-not-registered'), err('messaging/internal-error'), err('messaging/invalid-argument')]))
    .toEqual({ dead: ['b', 'd'], messageRefused: false });
  expect(push.deadTokens(['a', 'b'], [err('messaging/invalid-argument'), err('messaging/invalid-argument')]))
    .toEqual({ dead: [], messageRefused: true });
});

// ── P4 ──

// Expected: the SMS is off: sendSms calls nothing and says so.
// Result: passed on the first run (26 December 2026).
test('P4: sendSms sends nothing', async () => {
  const trap = new Proxy({}, { get: () => { throw new Error('touched'); } });
  expect(push.SMS_ON).toBe(false);
  await expect(push.sendSms(trap, 'alert', 'p1', ID)).resolves.toEqual({ sent: false, reason: 'off' });
});
