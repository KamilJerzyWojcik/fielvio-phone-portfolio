import { Miniflare, convertV4MiniflareOptions } from 'miniflare';
import { build } from 'esbuild';
import { generateKeyPairSync, sign, randomUUID } from 'node:crypto';
import { mkdtemp, rm, readdir } from 'node:fs/promises';
import { DatabaseSync } from 'node:sqlite';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

export async function eventually(predicate, timeout = 4000) {
  const deadline = Date.now() + timeout;
  while (Date.now() < deadline) { const value = await predicate(); if (value) return value; await new Promise(resolve => setTimeout(resolve, 15)); }
  throw new Error('condition not reached');
}
export async function workerFixture(t, bindings = {}) {
  const directory = await mkdtemp(join(tmpdir(), 'calling-workerd-'));
  const keys = generateKeyPairSync('ed25519');
  const calls = [], hangups = [], sockets = [], providerRequests = [], oauthRequests = [];
  const behavior = { holdDial: null, hangupBody: { data: { result: 'ok' } }, redirectDial: false, hangupDelayMs: 0 };
  const token = 'fixture-installation-token-1234567890123456789';
  const publicURL = 'https://calls.example';
  const auth = { authorization: `Bearer ${token}` };
  const output = await build({ entryPoints: ['cloudflare/worker.js'], bundle: true, write: false, format: 'esm', platform: 'neutral', external: ['node:*', 'cloudflare:workers'] });
  const options = { name: 'captionvox-calling-fixture', modules: true, script: output.outputFiles[0].text, compatibilityDate: '2026-09-11', compatibilityFlags: ['nodejs_compat'],
    durableObjects: { CALLS: { className: 'CallingInstallation', useSQLite: true } },
    bindings: { TELNYX_API_KEY: 'fixture-api-key', TELNYX_CONNECTION_ID: 'fixture-connection', TELNYX_FROM_NUMBER: '+48111222333', TELNYX_PUBLIC_KEY: keys.publicKey.export({ format: 'der', type: 'spki' }).subarray(-32).toString('base64'), CALLS_PUBLIC_URL: publicURL, CALLS_CLIENT_TOKEN: token, CALLS_ALLOWED_NUMBERS: '+48111222444', ...bindings },
    outboundService: async request => {
      providerRequests.push(request.url);
      const url = new URL(request.url);
      if (url.origin !== 'https://api.telnyx.com') throw new Error('Unexpected network destination');
      if (url.pathname === '/v2/oauth/token' || url.pathname.startsWith('/v2/phone_numbers/') || url.pathname.startsWith('/v2/call_control_applications/')) {
        const body = request.method === 'POST' ? Object.fromEntries(new URLSearchParams(await request.text())) : null;
        oauthRequests.push({ path: url.pathname, authorization: request.headers.get('authorization'), body });
        if (!behavior.oauth) throw new Error('OAuth fixture disabled');
        return behavior.oauth(url.pathname, body);
      }
      if (request.method === 'GET' && url.pathname.startsWith('/v2/calls/')) {
        const id = decodeURIComponent(url.pathname.split('/')[3]);
        return behavior.callStatus?.(id) ?? Response.json({ data: { call_control_id: id, is_alive: true } });
      }
      if (url.pathname.endsWith('/actions/streaming_start')) return Response.json({ data: { result: 'ok' } });
      const body = await request.json();
      if (url.pathname === '/v2/calls') {
        const call = { id: `v3:${randomUUID()}`, body }; calls.push(call);
        if (behavior.holdDial) await behavior.holdDial;
        if (behavior.redirectDial) return new Response(null, { status: 302, headers: { location: 'https://forbidden.invalid/must-not-follow' } });
        return Response.json({ data: { call_control_id: call.id } });
      }
      if (url.pathname.endsWith('/actions/hangup')) {
        hangups.push(decodeURIComponent(url.pathname.split('/')[3]));
        if (behavior.hangupDelayMs) await new Promise(resolve => setTimeout(resolve, behavior.hangupDelayMs));
        return Response.json(behavior.hangupBody);
      }
      throw new Error('Unexpected provider API path');
    }
  };
  let mf = new Miniflare({ ...convertV4MiniflareOptions(options), resourcePersistencePath: directory, logRequests: false }); await mf.ready;
  const signed = payload => {
    const timestamp = String(Math.floor(Date.now() / 1000));
    return { 'telnyx-timestamp': timestamp, 'telnyx-signature-ed25519': sign(null, Buffer.from(`${timestamp}|${payload}`), keys.privateKey).toString('base64') };
  };
  const request = (path, init = {}) => mf.dispatchFetch(publicURL + path, init);
  const upgrade = (path, headers = {}) => request(path, { headers: { upgrade: 'websocket', ...headers } });
  async function connect(path, headers) {
    const response = await upgrade(path, headers);
    if (response.status !== 101) throw new Error(`Upgrade ${response.status}: ${await response.text()}`);
    const ws = response.webSocket; ws.messages = [];
    ws.addEventListener('message', event => ws.messages.push(JSON.parse(event.data)));
    ws.accept(); sockets.push(ws); return ws;
  }
  const phone = (credential = auth) => connect('/v1/calls/socket', credential);
  function start(ws, requestID = randomUUID(), to = '+48111222444', fields = {}) { ws.send(JSON.stringify({ type: 'start', requestID, to, sourceLanguage: 'pl', targetLanguage: 'en', ...fields })); return requestID; }
  async function media(call, callID = call.id) {
    const url = new URL(call.body.stream_url); const ws = await connect(url.pathname + url.search, signed(call.body.stream_url));
    ws.send(JSON.stringify({ event: 'start', stream_id: 'test-stream', start: { call_control_id: callID, client_state: call.body.client_state, media_format: { encoding: 'PCMU', sample_rate: 8000, channels: 1 } } }));
    return ws;
  }
  async function webhook(call, type, valid = true, fields = {}) {
    const body = JSON.stringify({ data: { id: randomUUID(), event_type: type, payload: { call_control_id: call.id, client_state: call.body.client_state, connection_id: 'fixture-connection', ...fields } } });
    return request('/v1/telnyx/webhooks', { method: 'POST', body, headers: valid ? signed(body) : {} });
  }
  async function records() {
    const files = await readdir(directory, { recursive: true });
    const rows = [];
    for (const file of files.filter(name => name.endsWith('.sqlite'))) {
      const db = new DatabaseSync(join(directory, file), { readOnly: true });
      try {
        if (db.prepare("SELECT name FROM sqlite_master WHERE name='call_requests'").get()) rows.push(...db.prepare('SELECT record FROM call_requests').all().map(row => JSON.parse(row.record)));
      } finally { db.close(); }
    }
    return rows;
  }
  async function connectionRows() {
    const files = await readdir(directory, { recursive: true });
    const rows = [];
    for (const file of files.filter(name => name.endsWith('.sqlite'))) {
      const db = new DatabaseSync(join(directory, file), { readOnly: true });
      try {
        if (db.prepare("SELECT name FROM sqlite_master WHERE name='telnyx_connections'").get()) {
          rows.push(...db.prepare('SELECT * FROM telnyx_connections').all());
        }
      } finally { db.close(); }
    }
    return rows;
  }
  async function restart({ crash = false, bindings: changed = {}, mapRecords } = {}) {
    if (!crash) sockets.forEach(ws => { try { ws.close(); } catch {} }); sockets.length = 0;
    await mf.dispose(); Object.assign(options.bindings, changed);
    if (mapRecords) {
      const files = await readdir(directory, { recursive: true });
      for (const file of files.filter(name => name.endsWith('.sqlite'))) {
        const db = new DatabaseSync(join(directory, file));
        try {
          if (db.prepare("SELECT name FROM sqlite_master WHERE name='call_requests'").get()) {
            const rows = db.prepare('SELECT record FROM call_requests').all().map(row => JSON.parse(row.record));
            db.exec('DELETE FROM call_requests');
            const insert = db.prepare('INSERT INTO call_requests(request_id,created_at,record) VALUES(?,?,?)');
            for (const row of mapRecords(rows)) insert.run(row.requestID,row.createdAt,JSON.stringify(row));
          }
        } finally { db.close(); }
      }
    }
    mf = new Miniflare({ ...convertV4MiniflareOptions(options), resourcePersistencePath: directory, logRequests: false }); await mf.ready; }
  t.after(async () => { sockets.forEach(ws => { try { ws.close(); } catch {} }); await mf.dispose(); await rm(directory, { recursive: true, force: true }); });
  return { request, upgrade, connect, auth, phone, media, start, webhook, calls, hangups, providerRequests, oauthRequests, restart, behavior, records, connectionRows, signed };
}
