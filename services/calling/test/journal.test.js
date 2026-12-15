import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, rmSync, writeFileSync, statSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { randomUUID } from 'node:crypto';
import { RequestJournal } from '../src/journal.js';
import { reservationLifetime } from '../src/request-records.js';

function setup(t, maxRecords = 2) {
  const directory = mkdtempSync(join(tmpdir(), 'calling-journal-'));
  t.after(() => rmSync(directory, { recursive: true, force: true }));
  const limits = { retentionMs: 7 * 86400000, maxRecords };
  return { directory, limits, journal: new RequestJournal(directory, limits) };
}
const record = () => ({ requestID: randomUUID(), createdAt: Date.now(), ...reservationLifetime(Date.now(), { setupMs: 45000, maxCallMs: 600000, providerTimeoutMs: 8000 }), recoveryAfter: 0, clientState: 'random-state', streamURL: 'wss://example.com/media', callID: null, ended: false, hangupAcknowledged: false });

test('durable reservation survives reopening; private audio/number/token fields never persist', t => {
  const f = setup(t); const item = record();
  f.journal.save({ ...item, phone: '+48111222333', payload: 'secret-audio', token: 'secret-token' });
  const loaded = new RequestJournal(f.directory, f.limits).records.get(item.requestID);
  assert.deepEqual(loaded, item);
  assert.equal(statSync(join(f.directory, 'requests.json')).mode & 0o777, 0o600);
});

test('capacity fails closed while existing records remain updateable', t => {
  const f = setup(t, 1); const item = record(); f.journal.save(item);
  assert.throws(() => f.journal.save(record()), /STATE_CAPACITY/);
  f.journal.save({ ...item, callID: 'v3:owned', ended: true });
  assert.equal(new RequestJournal(f.directory, f.limits).records.get(item.requestID).callID, 'v3:owned');
});

test('corrupt or malformed journal refuses startup instead of erasing replay protection', t => {
  const f = setup(t);
  for (const contents of ['{', '{}', '[{}]']) {
    writeFileSync(join(f.directory, 'requests.json'), contents);
    assert.throws(() => new RequestJournal(f.directory, f.limits));
  }
});

test('legacy reservations use the maximum original provider lifetime, independent of reduced config', t => {
  const f = setup(t); const item = record();
  delete item.dialNotAfter; delete item.expiresAt; delete item.recoveryAfter;
  writeFileSync(join(f.directory, 'requests.json'), JSON.stringify([item]));
  const loaded = new RequestJournal(f.directory, f.limits).records.get(item.requestID);
  assert.equal(loaded.dialNotAfter, item.createdAt + 120000);
  assert.equal(loaded.expiresAt, item.createdAt + 3848000);
});
