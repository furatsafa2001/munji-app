/**
 * The task queue behind a small interface, so the tests use a fake one.
 *
 *   enqueue(timer, data, {scheduleMs, id}) → true when added, false when a
 *   task with that id exists (or ran in the last hour or so)
 */
const { getFunctions } = require('firebase-admin/functions');

const REGION = 'me-central1';

function cloudTasksQueue() {
  const queues = new Map();
  const queueOf = (timer) => {
    if (!queues.has(timer)) {
      queues.set(timer, getFunctions().taskQueue(`locations/${REGION}/functions/${timer}`));
    }
    return queues.get(timer);
  };
  return {
    async enqueue(timer, data, { scheduleMs, id }) {
      try {
        await queueOf(timer).enqueue(data, { scheduleTime: new Date(scheduleMs), id });
        return true;
      } catch (e) {
        if (e && e.code === 'functions/task-already-exists') return false;
        throw e;
      }
    }
  };
}

module.exports = { cloudTasksQueue, REGION };
