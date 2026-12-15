import test from 'node:test';
import assert from 'node:assert/strict';
import { generateKeyPairSync, sign } from 'node:crypto';
import { verifyTelnyx, authorized } from '../src/security.js';
import { loadConfig } from '../src/config.js';

test('signature covers exact bytes or stream URL, has bounded age and cannot be omitted', () => {
  const { privateKey, publicKey } = generateKeyPairSync('ed25519');
  const timestamp = '1800000000';
  const exact = 'wss://calls.example/v1/telnyx/media?session=a%2Fb&nonce=123';
  const headers = { 'telnyx-timestamp': timestamp, 'telnyx-signature-ed25519': sign(null, Buffer.from(`${timestamp}|${exact}`), privateKey).toString('base64') };
  assert.equal(verifyTelnyx(headers, exact, publicKey, 1800000000000), true);
  assert.equal(verifyTelnyx(headers, exact.replace('%2F', '/'), publicKey, 1800000000000), false);
  assert.equal(verifyTelnyx(headers, exact, publicKey, 1800000301000), false);
  assert.equal(verifyTelnyx(headers, exact, publicKey, 1799999699000), false);
  assert.equal(verifyTelnyx({}, exact, publicKey, 1800000000000), false);
  assert.equal(verifyTelnyx({ ...headers, 'telnyx-timestamp': '1800000000.0' }, exact, publicKey, 1800000000000), false);
});

test('bearer auth rejects query tokens, missing or partial credentials', () => {
  assert.equal(authorized({ authorization: 'Bearer abc' }, 'abc'), true);
  assert.equal(authorized({}, ''), false);
  assert.equal(authorized({ authorization: 'Bearer ab' }, 'abc'), false);
  assert.equal(authorized({ authorization: 'Basic abc' }, 'abc'), false);
});

test('configuration is closed without real required values, HTTPS, key and explicit destinations', () => {
  const { publicKey } = generateKeyPairSync('ed25519');
  const env = { TELNYX_API_KEY: 'test-server-key', TELNYX_CONNECTION_ID: '123', TELNYX_FROM_NUMBER: '+48111222333', TELNYX_PUBLIC_KEY: publicKey.export({ format: 'der', type: 'spki' }).subarray(-32).toString('base64'), CALLS_PUBLIC_URL: 'https://calls.example', CALLS_CLIENT_TOKEN: 'x'.repeat(48), CALLS_ALLOWED_NUMBERS: '+48111222444,+48111222555' };
  assert.equal(loadConfig(env).configured, true);
  for (const name of Object.keys(env)) assert.equal(loadConfig({ ...env, [name]: '' }).configured, false, name);
  for (const url of ['http://calls.example', 'https://user:pass@calls.example', 'https://calls.example/path', 'https://calls.example?secret=1']) assert.equal(loadConfig({ ...env, CALLS_PUBLIC_URL: url }).configured, false);
  assert.equal(loadConfig({ ...env, CALLS_ALLOWED_NUMBERS: '*' }).configured, false);
  assert.equal(loadConfig({ ...env, CALLS_DESTINATION_POLICY: 'global' }).configured, false);
  assert.equal(loadConfig({ ...env, CALLS_DESTINATION_POLICY: 'eu', CALLS_ALLOWED_NUMBERS: '' }).configured, true);
});
