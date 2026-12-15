import test from 'node:test';
import assert from 'node:assert/strict';
import { EventEmitter } from 'node:events';
import { generateKeyPairSync, randomUUID } from 'node:crypto';
import { createCallService } from '../src/call-service.js';
import { loadConfig } from '../src/config.js';

class Socket extends EventEmitter {
  readyState = 1;
  messages = [];
  send(value) { this.messages.push(JSON.parse(value)); }
  close() { this.readyState = 3; this.emit('close'); }
  terminate() { this.close(); }
  input(value) { this.emit('message', JSON.stringify(value), false); }
}
const settle = () => new Promise(resolve => setImmediate(resolve));
function service(t, sync) {
  const { publicKey } = generateKeyPairSync('ed25519');
  const config = loadConfig({ TELNYX_API_KEY: 'fixture', TELNYX_CONNECTION_ID: 'fixture', TELNYX_FROM_NUMBER: '+48111222333',
    TELNYX_PUBLIC_KEY: publicKey.export({ format: 'pem', type: 'spki' }), CALLS_PUBLIC_URL: 'https://calls.example',
    CALLS_CLIENT_TOKEN: 'fixture-token-12345678901234567890', CALLS_ALLOWED_NUMBERS: '+48111222444' });
  const effects = [];
  const instance = createCallService({ config, journalFactory: () => ({ records: new Map(), save() {}, sync }),
    telnyx: { dial: async () => { effects.push('dial'); return 'v3:owned'; }, hangup: async () => { effects.push('hangup'); } } });
  const phone = new Socket(); instance.accept(phone, { status: 101 });
  t.after(() => instance.close());
  phone.input({ type: 'start', requestID: randomUUID(), to: '+48111222444', sourceLanguage: 'pl', targetLanguage: 'en' });
  return { instance, phone, effects, config };
}

test('stop while durable reservation is pending cannot dial later', async t => {
  let release; const commit = new Promise(resolve => { release = resolve; });
  const f = service(t, () => commit);
  await settle(); assert.deepEqual(f.effects, []);
  f.phone.input({ type: 'stop' }); release(); await settle();
  assert.deepEqual(f.effects, []);
  assert.equal(f.phone.messages.find(m => m.state === 'ended')?.terminationConfirmed, true);
});

test('durable commit failure closes service and confirms that no dial was attempted', async t => {
  const f = service(t, async () => { throw new Error('disk unavailable'); });
  await settle();
  assert.deepEqual(f.effects, []);
  assert.ok(f.phone.messages.some(m => m.code === 'STORAGE_UNAVAILABLE'));
  assert.equal(f.phone.messages.find(m => m.state === 'ended')?.terminationConfirmed, true);
  assert.equal(f.instance.http({ method: 'GET', path: '/v1/calls/config', headers: { authorization: `Bearer ${f.config.token}` } }).body.configured, false);
});

test('a delayed reservation cannot dial after its immutable admission deadline even before the timer runs', async t => {
  let now = Date.now(), release;
  t.mock.method(Date, 'now', () => now);
  const f = service(t, () => new Promise(resolve => { release = resolve; }));
  now += f.config.limits.setupMs + 1;
  release(); await settle();
  assert.deepEqual(f.effects, []);
  assert.ok(f.phone.messages.some(m => m.code === 'CALL_SETUP_TIMEOUT'));
  assert.equal(f.phone.messages.find(m => m.state === 'ended')?.terminationConfirmed, true);
});
