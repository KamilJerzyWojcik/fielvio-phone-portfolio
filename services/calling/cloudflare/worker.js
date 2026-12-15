import { DurableObject } from 'cloudflare:workers';
import { Buffer } from 'node:buffer';
import { createCallService } from '../src/call-service.js';
import { loadConfig } from '../src/config.js';
import { SQLiteJournal } from './sqlite-journal.js';
import { SQLiteTelnyxConnections } from './sqlite-telnyx-connections.js';

// Runtime-only socket surface. All admission, ownership and media rules remain
// in call-service.js. Cloudflare handles WebSocket control pings automatically.
class WorkerSocket {
  constructor(socket) { this.socket = socket; socket.binaryType = 'arraybuffer'; }
  get readyState() { return this.socket.readyState; }
  get bufferedAmount() { return this.socket.bufferedAmount; }
  send(value) { this.socket.send(value); }
  close(code = 1000) { if (this.readyState < 2) this.socket.close(code); }
  terminate() { this.close(1011); }
  on(name, callback) {
    this.socket.addEventListener(name, event => name === 'message' ? callback(typeof event.data === 'string' ? event.data : '', typeof event.data !== 'string') : callback());
  }
  once(name, callback) { this.socket.addEventListener(name, callback, { once: true }); }
}

function response(result) {
  const init = { status: result.status, headers: { 'cache-control': 'no-store', ...result.headers } };
  return result.body === undefined ? new Response(null, init) : Response.json(result.body, init);
}
async function readBody(request, maximum) {
  if (!request.body) return Buffer.alloc(0);
  const reader = request.body.getReader(); const chunks = []; let size = 0;
  try {
    for (;;) {
      const { done, value } = await reader.read(); if (done) break;
      size += value.byteLength;
      if (size > maximum) { await reader.cancel(); return null; }
      chunks.push(Buffer.from(value));
    }
    return Buffer.concat(chunks);
  } finally { reader.releaseLock(); }
}

export class CallingInstallation extends DurableObject {
  constructor(ctx, env) {
    super(ctx, env);
    this.config = loadConfig(env);
    this.service = createCallService({ config: this.config,
      journalFactory: () => new SQLiteJournal(ctx.storage, this.config.limits),
      connectionsStore: this.config.configured ? new SQLiteTelnyxConnections(ctx.storage) : null,
      waitUntil: promise => ctx.waitUntil(promise),
      // Never log body, headers, provider errors, query strings or credentials.
      log: value => console.log(JSON.stringify(value)) });
    // Network cleanup must never hold the constructor's 30-second input gate.
    // The common service fences phone admission while unresolved records live.
    ctx.waitUntil(this.service.recover());
  }
  async fetch(request) {
    const url = new URL(request.url); const path = url.pathname + url.search;
    const headers = Object.fromEntries(request.headers);
    if (request.headers.get('upgrade')?.toLowerCase() === 'websocket') {
      const route = this.service.upgrade({ path, headers });
      if (route.status !== 101) return response({ status: route.status, body: { error: route.error ?? 'UPGRADE_REJECTED' } });
      const [client, server] = Object.values(new WebSocketPair());
      // Active PCM resampling/20ms pacing requires in-memory state. No hibernation.
      const socket = new WorkerSocket(server);
      server.accept();
      this.service.accept(socket, route);
      return new Response(null, { status: 101, webSocket: client });
    }
    const body = await readBody(request, this.config.limits.maxWebhookBytes);
    if (body === null) return response({ status: 413, body: { error: 'TOO_LARGE' } });
    return response(await this.service.http({ method: request.method, path, headers, body }));
  }
  async alarm() { await this.service.expire(); }
}

export default {
  async fetch(request, env) {
    try {
      // One stable object owns this private installation's call and replay ledger.
      return await env.CALLS.getByName('installation').fetch(request);
    } catch { return response({ status: 503, body: { error: 'SERVICE_UNAVAILABLE' } }); }
  }
};
