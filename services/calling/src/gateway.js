import http from 'node:http';
import { WebSocketServer } from 'ws';
import { createCallService } from './call-service.js';
import { RequestJournal } from './journal.js';

// Node adapter: no call, authentication or audio policy lives here.
export function createGateway({ config, telnyx, log }) {
  const service = createCallService({ config, telnyx, log, journalFactory: () => new RequestJournal(config.stateDirectory, config.limits) });
  function reply(res, result) { res.writeHead(result.status, { 'content-type': 'application/json', 'cache-control': 'no-store', ...result.headers }); res.end(JSON.stringify(result.body)); }
  const server = http.createServer(async (req, res) => {
    try {
      const parts = []; let size = 0;
      for await (const part of req) {
        size += part.length;
        if (size > config.limits.maxWebhookBytes) return reply(res, { status: 413, body: { error: 'TOO_LARGE' } });
        parts.push(part);
      }
      reply(res, await service.http({ method: req.method, path: req.url, headers: req.headers, body: Buffer.concat(parts) }));
    } catch { if (!res.headersSent) reply(res, { status: 400, body: { error: 'INVALID_REQUEST' } }); else res.end(); }
  });
  server.requestTimeout = 10000; server.headersTimeout = 10000; server.keepAliveTimeout = 5000; server.maxConnections = 64;
  const wss = new WebSocketServer({ noServer: true, maxPayload: config.limits.maxFrameBytes, perMessageDeflate: false });
  server.on('upgrade', (req, socket, head) => {
    const route = service.upgrade({ path: req.url, headers: req.headers });
    if (route.status !== 101) { socket.end(`HTTP/1.1 ${route.status} Rejected\r\nConnection: close\r\nContent-Length: 0\r\n\r\n`); return; }
    wss.handleUpgrade(req, socket, head, ws => {
      ws.alive = true; ws.on('pong', () => { ws.alive = true; });
      service.accept(ws, route);
    });
  });
  const heartbeat = setInterval(() => {
    for (const ws of service.clients) { if (!ws.alive) ws.terminate(); else { ws.alive = false; ws.ping(); } }
    void service.expire();
  }, config.limits.heartbeatMs); heartbeat.unref();
  let closePromise;
  return {
    server,
    async listen(port = config.port, host = config.host) {
      void service.recover();
      await new Promise((resolve, reject) => { server.once('error', reject); server.listen(port, host, () => { server.removeListener('error', reject); resolve(); }); });
    },
    close() {
      if (!closePromise) closePromise = (async () => { clearInterval(heartbeat); await service.close(); wss.close(); await new Promise(resolve => server.close(resolve)); })();
      return closePromise;
    }
  };
}
