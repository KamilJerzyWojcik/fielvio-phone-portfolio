// Local-only Telnyx fixture: no Telnyx credentials or outbound network calls.
import http from 'node:http';
import { generateKeyPairSync, sign, randomUUID } from 'node:crypto';
import { mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { WebSocket } from 'ws';
import { loadConfig } from '../src/config.js';
import { createGateway } from '../src/gateway.js';
import { createTelnyxClient } from '../src/telnyx.js';

export async function eventually(predicate, timeout = 2500) {
  const deadline = Date.now() + timeout;
  while (Date.now() < deadline) {
    const value = predicate();
    if (value) return value;
    await new Promise(resolve => setTimeout(resolve, 10));
  }
  throw new Error('condition not reached');
}

export async function socket(url, headers = {}) {
  const ws = new WebSocket(url, { headers });
  ws.messages = [];
  ws.on('message', raw => ws.messages.push(JSON.parse(raw)));
  await new Promise((resolve, reject) => { ws.once('open', resolve); ws.once('error', reject); });
  return ws;
}

export async function fixture(t, limits = {}) {
  const keys = generateKeyPairSync('ed25519');
  const stateDirectory = await mkdtemp(join(tmpdir(), 'captionvox-calls-test-'));
  const calls = [], hangups = [], logs = [];
  const behavior = { dialStatus: 200, dialBody: null, dialDelayMs: 0, loseDialResponse: false, hangupStatus: 200, hangupDelayMs: 0, hangupBody: { data: { result: 'ok' } } };
  const provider = http.createServer(async (req, res) => {
    const parts = []; for await (const chunk of req) parts.push(chunk);
    const body = JSON.parse(Buffer.concat(parts));
    if (req.url === '/v2/calls') {
      const call = { body, id: `v3:${randomUUID()}`, authorization: req.headers.authorization };
      calls.push(call);
      if (behavior.dialDelayMs) await new Promise(resolve => setTimeout(resolve, behavior.dialDelayMs));
      if (behavior.loseDialResponse) { req.socket.destroy(); return; }
      res.writeHead(behavior.dialStatus, { 'content-type': 'application/json' });
      res.end(JSON.stringify(behavior.dialBody ?? { data: { call_control_id: call.id } }));
    } else if (/\/actions\/hangup$/.test(req.url)) {
      hangups.push({ id: decodeURIComponent(req.url.split('/')[3]), body });
      if (behavior.hangupDelayMs) await new Promise(resolve => setTimeout(resolve, behavior.hangupDelayMs));
      res.writeHead(behavior.hangupStatus, { 'content-type': 'application/json' }); res.end(JSON.stringify(behavior.hangupBody));
    } else { res.writeHead(404).end(); }
  });
  await new Promise(resolve => provider.listen(0, '127.0.0.1', resolve));
  const config = loadConfig({ TELNYX_API_KEY: 'test-only-api-key', TELNYX_CONNECTION_ID: 'test-connection', TELNYX_FROM_NUMBER: '+48111222333', TELNYX_PUBLIC_KEY: keys.publicKey.export({ format: 'der', type: 'spki' }).subarray(-32).toString('base64'), CALLS_PUBLIC_URL: 'https://calls.example', CALLS_CLIENT_TOKEN: 'test-installation-token-1234567890123456789', CALLS_ALLOWED_NUMBERS: '+48111222444', CALLS_STATE_DIR: stateDirectory });
  Object.assign(config.limits, { heartbeatMs: 5000, ...limits });
  const telnyx = createTelnyxClient({ apiKey: config.apiKey, baseURL: `http://127.0.0.1:${provider.address().port}/v2`, timeoutMs: config.limits.providerTimeoutMs });
  const gateway = createGateway({ config, telnyx, log: event => logs.push(event) });
  await gateway.listen(0, '127.0.0.1');
  const origin = `http://127.0.0.1:${gateway.server.address().port}`;
  const wsOrigin = origin.replace('http:', 'ws:');
  const auth = { authorization: `Bearer ${config.token}` };
  const signHeaders = (payload, timestamp = Math.floor(Date.now() / 1000).toString()) => ({ 'telnyx-timestamp': timestamp, 'telnyx-signature-ed25519': sign(null, Buffer.concat([Buffer.from(`${timestamp}|`), Buffer.from(payload)]), keys.privateKey).toString('base64') });
  const clients = [];
  async function phone() { const ws = await socket(`${wsOrigin}/v1/calls/socket`, auth); clients.push(ws); return ws; }
  async function webhook(call, eventType, overrides = {}, headers) {
    const raw = JSON.stringify({ data: { id: randomUUID(), event_type: eventType, occurred_at: new Date().toISOString(), payload: { call_control_id: call.id, client_state: call.body.client_state, connection_id: config.connectionID, ...overrides } } });
    return fetch(`${origin}/v1/telnyx/webhooks`, { method: 'POST', body: raw, headers: { 'content-type': 'application/json', ...(headers ?? signHeaders(raw)) } });
  }
  async function media(call, { wrongID = false, signedURL } = {}) {
    const url = new URL(call.body.stream_url);
    const ws = await socket(`${wsOrigin}${url.pathname}${url.search}`, signHeaders(signedURL ?? call.body.stream_url)); clients.push(ws);
    ws.send(JSON.stringify({ event: 'connected', version: '1.0.0' }));
    ws.send(JSON.stringify({ event: 'start', stream_id: 'stream-1', start: { call_control_id: wrongID ? 'v3:unrelated-call' : call.id, client_state: call.body.client_state, media_format: { encoding: 'PCMU', sample_rate: 8000, channels: 1 } } }));
    return ws;
  }
  const start = (ws, requestID = randomUUID(), to = '+48111222444') => { ws.send(JSON.stringify({ type: 'start', requestID, to, sourceLanguage: 'pl', targetLanguage: 'en' })); return requestID; };
  t.after(async () => {
    clients.forEach(ws => ws.terminate());
    await gateway.close();
    await new Promise(resolve => provider.close(resolve));
    await rm(stateDirectory, { recursive: true, force: true });
  });
  return { config, gateway, telnyx, origin, wsOrigin, auth, phone, webhook, media, start, calls, hangups, signHeaders, behavior, clients, logs };
}
