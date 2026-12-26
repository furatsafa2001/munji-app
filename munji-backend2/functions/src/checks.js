// Shape checks shared by the recording trigger and the alert functions.
// No Firebase here, so the unit tests can load it without the emulator.

// The id the phone makes for an alert (alert contract, decision 6).
const EVENT_ID = /^[0-9a-f]{32}$/;

const text = (v) => (typeof v === 'string' && /^[A-Za-z0-9._-]{1,64}$/.test(v) ? v : null);

module.exports = { EVENT_ID, text };
