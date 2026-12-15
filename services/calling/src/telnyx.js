import { Buffer } from 'node:buffer';

export function providerDiagnostics(error) {
  return {
    ...(Number.isInteger(error?.httpStatus) && error.httpStatus >= 100 && error.httpStatus <= 599 ? { httpStatus: error.httpStatus } : {}),
    ...(Array.isArray(error?.providerCodes) ? { providerCodes: [...new Set(error.providerCodes.filter(code => typeof code === 'string' && /^\d{3,10}$/.test(code)))].slice(0, 4) } : {})
  };
}

export class ProviderError extends Error {
  constructor(code, diagnostics = {}) { super(code); this.code = code; Object.assign(this, providerDiagnostics(diagnostics)); }
}

async function errorCodes(response) {
  if (!response.body) return [];
  const reader = response.body.getReader(); const chunks = []; let size = 0;
  try {
    for (;;) {
      const { done, value } = await reader.read(); if (done) break;
      size += value.byteLength;
      if (size > 8192) { await reader.cancel(); return []; }
      chunks.push(Buffer.from(value));
    }
    const payload = JSON.parse(Buffer.concat(chunks).toString('utf8'));
    return Array.isArray(payload?.errors) ? payload.errors.slice(0, 16).map(item => item?.code) : [];
  } catch { return []; }
  finally { reader.releaseLock(); }
}

export function createTelnyxClient({ apiKey, baseURL = 'https://api.telnyx.com/v2', timeoutMs = 8000 }) {
  async function post(path, body, dial) {
    // A timeout or 5xx is ambiguous. Never retry a dial automatically.
    try {
      const response = await fetch(`${baseURL}${path}`, { method: 'POST', redirect: 'manual', headers: { authorization: `Bearer ${apiKey}`, 'content-type': 'application/json' }, body: JSON.stringify(body), signal: AbortSignal.timeout(timeoutMs) });
      if (!response.ok) {
        const diagnostics = { httpStatus: response.status, providerCodes: await errorCodes(response) };
        throw new ProviderError(dial && response.status >= 400 && response.status < 500 && response.status !== 408 ? 'DIAL_REJECTED' : dial ? 'DIAL_UNCERTAIN' : 'HANGUP_UNCONFIRMED', diagnostics);
      }
      try { return { payload: await response.json(), httpStatus: response.status }; }
      catch { throw new ProviderError(dial ? 'DIAL_UNCERTAIN' : 'HANGUP_UNCONFIRMED', { httpStatus: response.status }); }
    } catch (error) {
      if (error instanceof ProviderError) throw error;
      throw new ProviderError(dial ? 'DIAL_UNCERTAIN' : 'HANGUP_UNCONFIRMED');
    }
  }
  return {
    async dial(body) {
      const response = await post('/calls', body, true);
      const id = response.payload?.data?.call_control_id;
      if (typeof id !== 'string' || !id.length || id.length > 512) throw new ProviderError('DIAL_UNCERTAIN', response);
      return id;
    },
    async hangup(id, commandID) {
      const response = await post(`/calls/${encodeURIComponent(id)}/actions/hangup`, { command_id: commandID }, false);
      if (response.payload?.data?.result !== 'ok') throw new ProviderError('HANGUP_UNCONFIRMED', response);
    },
    async isEnded(id) {
      const response = await fetch(`${baseURL}/calls/${encodeURIComponent(id)}`, { method: 'GET', redirect: 'manual',
        headers: { authorization: `Bearer ${apiKey}` }, signal: AbortSignal.timeout(timeoutMs) });
      if (!response.ok) {
        const providerCodes = await errorCodes(response);
        throw new ProviderError('HANGUP_UNCONFIRMED', { httpStatus: response.status, providerCodes });
      }
      const data = (await response.json())?.data;
      return data?.call_control_id === id && data.is_alive === false && typeof data.end_time === 'string'
        && Number.isFinite(Date.parse(data.end_time));
    },
    async startMedia(id, parameters) {
      const response = await post(`/calls/${encodeURIComponent(id)}/actions/streaming_start`, parameters, false);
      if (response.payload?.data?.result !== 'ok') throw new ProviderError('STREAM_START_FAILED', response);
    }
  };
}
