/**
 * A small Firestore in memory for the tests that run with no emulator
 * (aiReports.test.js, exampleStrips.test.js). Only what those functions use:
 * doc().get/create/set/delete, runTransaction with get/set/create, and
 * collectionGroup().where(==, in, <).limit().get(). Every write is counted
 * and logged by path, so a test can say "nothing written".
 */

const admin = require('firebase-admin');

const { Timestamp } = admin.firestore;

// A stand-in for FieldValue.serverTimestamp(): a test checks it was asked for.
const SERVER_TIME = Object.freeze({ serverTime: true });
const FieldValue = Object.freeze({ serverTimestamp: () => SERVER_TIME });

function alreadyExists(path) {
  const e = new Error(`already exists: ${path}`);
  e.code = 6; // ALREADY_EXISTS, as the Admin SDK gives it
  return e;
}

function comparable(v) {
  return v instanceof Timestamp ? v.toMillis() : v;
}

class FakeFirestore {
  constructor() {
    this.data = new Map();
    this.writes = [];      // [{ op, path }]
    this.reads = [];       // paths read with get()
  }

  snap(path) {
    const d = this.data.get(path);
    const ref = this.doc(path);
    return {
      exists: d !== undefined,
      id: path.split('/').pop(),
      ref,
      data: () => (d === undefined ? undefined : { ...d }),
      get: (field) => (d === undefined ? undefined : d[field])
    };
  }

  write(op, path, value) {
    this.writes.push({ op, path });
    if (op === 'delete') this.data.delete(path);
    else this.data.set(path, { ...value });
  }

  doc(path) {
    return {
      path,
      get: async () => {
        this.reads.push(path);
        return this.snap(path);
      },
      create: async (v) => {
        if (this.data.has(path)) throw alreadyExists(path);
        this.write('create', path, v);
      },
      set: async (v) => this.write('set', path, v),
      update: async (v) => this.write('update', path, { ...this.data.get(path), ...v }),
      delete: async () => this.write('delete', path)
    };
  }

  /** Writes are applied when fn's promise resolves, as a commit. */
  async runTransaction(fn) {
    this.transactions = (this.transactions || 0) + 1;
    const pending = [];
    const tx = {
      get: async (ref) => {
        this.reads.push(ref.path);
        return this.snap(ref.path);
      },
      set: (ref, v) => pending.push(['set', ref.path, v]),
      update: (ref, v) => pending.push(['update', ref.path, v]),
      create: (ref, v) => pending.push(['create', ref.path, v])
    };
    const out = await fn(tx);
    for (const [op, path, v] of pending) {
      if (op === 'create' && this.data.has(path)) throw alreadyExists(path);
      this.write(op, path, op === 'update' ? { ...this.data.get(path), ...v } : v);
    }
    return out;
  }

  collectionGroup(name) {
    const filters = [];
    let max = Infinity;
    const q = {
      where: (field, op, value) => {
        filters.push({ field, op, value });
        return q;
      },
      limit: (n) => {
        max = n;
        return q;
      },
      get: async () => {
        const docs = [];
        for (const [path, d] of this.data) {
          const parts = path.split('/');
          if (parts.length % 2 !== 0 || parts[parts.length - 2] !== name) continue;
          const ok = filters.every(({ field, op, value }) => {
            const v = comparable(d[field]);
            switch (op) {
              case '==': return v === comparable(value);
              case 'in': return value.includes(v);
              case '<': return v !== undefined && v < comparable(value);
              default: throw new Error(`op ${op} not in the fake`);
            }
          });
          if (ok) docs.push(this.snap(path));
          if (docs.length >= max) break;
        }
        return { empty: docs.length === 0, size: docs.length, docs };
      }
    };
    return q;
  }
}

/** Storage files in memory: bucket(name).file(path).download/delete. */
class FakeStorage {
  constructor() {
    this.files = new Map();  // `${bucket}/${path}` -> Buffer
    this.deleted = [];
  }

  bucket(name) {
    return {
      file: (path) => {
        const key = `${name}/${path}`;
        return {
          download: async () => [this.files.get(key)],
          delete: async () => {
            this.deleted.push(path);
            this.files.delete(key);
          }
        };
      }
    };
  }
}

module.exports = { FakeFirestore, FakeStorage, FieldValue, SERVER_TIME, Timestamp };
