import { Buffer } from 'node:buffer';
import { issuePhoneGrant, MAX_PHONE_GRANT_SECONDS } from './security.js';

const API = 'https://api.telnyx.com/v2';
const AUTHORIZE = `${API}/oauth/authorize`;
const TOKEN = `${API}/oauth/token`;
const SCOPE = 'numbers.read voice.read';
const CAPTIONVOX_CALLBACK = 'captionvox-telnyx://oauth/callback';
const FIELVIO_PHONE_CALLBACK = 'fielvio-phone-telnyx://oauth/callback';
const FIELVIO_PHONE_STATE = /^fp_[A-Za-z0-9_-]{43}$/;
const PREFIX = '/v1/calls/telnyx';
const STATE = /^[A-Za-z0-9_-]{22,128}$/;
const CHALLENGE = /^[A-Za-z0-9_-]{43}$/;
const VERIFIER = /^[A-Za-z0-9._~-]{43,128}$/;
const CODE = /^[\x21-\x7e]{1,2048}$/;
const TOKEN_VALUE = /^[\x21-\x7e]{1,8192}$/;
const RESPONSE_BYTES = 32768;
const MAX_SIMULTANEOUS_EXCHANGES = 4;
const OAUTH_ERRORS = new Set(['access_denied', 'server_error', 'temporarily_unavailable', 'invalid_request', 'unauthorized_client', 'unsupported_response_type', 'invalid_scope']);

const valid = (pattern, value) => typeof value === 'string' && pattern.test(value);
const only = (params, key) => params.getAll(key).length === 1 ? params.get(key) : null;
const reply = (status, body) => ({ status, body });
const redirect = url => ({ status: 302, headers: { location: url.toString(), 'referrer-policy': 'no-referrer' } });
const invalid = () => reply(400, { error: 'INVALID_OAUTH_REQUEST' });

async function providerJSON(response) {
  if (!response.body) throw new Error('Missing provider response');
  const reader = response.body.getReader();
  const parts = [];
  let bytes = 0;
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) return JSON.parse(Buffer.concat(parts).toString('utf8'));
      bytes += value.byteLength;
      if (bytes > RESPONSE_BYTES) {
        await reader.cancel();
        throw new Error('Provider response too large');
      }
      parts.push(Buffer.from(value));
    }
  } finally { reader.releaseLock(); }
}

export function createTelnyxOAuth(config, connections) {
  const oauth = config.oauth;
  let activeExchanges = 0;
  const redirectURI = `${config.publicURL}${PREFIX}/callback`;
  const providerFetch = (url, init) => fetch(url, { ...init, redirect: 'manual', signal: AbortSignal.timeout(config.limits.providerTimeoutMs) });

  async function readResource(path, id, accessToken) {
    const response = await providerFetch(`${API}/${path}/${encodeURIComponent(id)}`, { headers: { authorization: `Bearer ${accessToken}` } });
    if (response.ok) return (await providerJSON(response))?.data;
    await response.body?.cancel();
    if ([401, 403, 404].includes(response.status)) return null;
    throw new Error('Provider resource unavailable');
  }

  async function providerAllowsNumber(accessToken) {
    const [number, app] = await Promise.all([
      readResource('phone_numbers', oauth.numberID, accessToken),
      readResource('call_control_applications', config.connectionID, accessToken)
    ]);
    return number?.id === oauth.numberID && number.phone_number === config.fromNumber && number.status === 'active' &&
      app?.id === config.connectionID && app.active === true && valid(CODE, app.outbound?.outbound_voice_profile_id);
  }

  async function requestToken(form) {
    const start = Math.floor(Date.now() / 1000);
    const formValue = value => new URLSearchParams([['', value]]).toString().slice(1);
    const basic = Buffer.from(`${formValue(oauth.clientID)}:${formValue(oauth.clientSecret)}`).toString('base64');
    const response = await providerFetch(TOKEN, {
      method: 'POST',
      headers: { authorization: `Basic ${basic}`, 'content-type': 'application/x-www-form-urlencoded' },
      body: new URLSearchParams(form)
    });
    if (!response.ok) {
      if (form.grant_type === 'authorization_code' && [400, 401, 403].includes(response.status)) {
        await response.body?.cancel();
        return null;
      }
      if (form.grant_type === 'refresh_token' && response.status === 400) {
        const value = await providerJSON(response);
        if (['invalid_grant', 'unsupported_grant_type', 'unauthorized_client'].includes(value?.error)) return null;
      } else {
        await response.body?.cancel();
      }
      throw new Error('Provider exchange unavailable');
    }
    const token = await providerJSON(response);
    if (typeof token?.token_type !== 'string' || token.token_type.toLowerCase() !== 'bearer' ||
        !valid(TOKEN_VALUE, token.access_token) || !Number.isSafeInteger(token.expires_in) || token.expires_in <= 0 ||
        (token.refresh_token !== undefined && token.refresh_token !== null && !valid(TOKEN_VALUE, token.refresh_token))) {
      throw new Error('Invalid provider token response');
    }
    return { accessToken: token.access_token, refreshToken: token.refresh_token, expiresAt: start + Math.min(MAX_PHONE_GRANT_SECONDS, token.expires_in) };
  }

  const renewProvider = refreshToken => requestToken({ grant_type: 'refresh_token', refresh_token: refreshToken });

  async function exchange(body) {
    if (body.length > 8192) return reply(413, { error: 'TOO_LARGE' });
    let input;
    try { input = JSON.parse(body); } catch { return invalid(); }
    if (!valid(CODE, input?.code) || !valid(VERIFIER, input?.codeVerifier) ||
        (input.version !== undefined && input.version !== 2)) return invalid();
    const token = await requestToken({ grant_type: 'authorization_code', redirect_uri: redirectURI, code: input.code, code_verifier: input.codeVerifier });
    if (!token) return reply(401, { error: 'OAUTH_EXCHANGE_REJECTED' });
    if (!await providerAllowsNumber(token.accessToken)) return reply(200, { numbers: [] });
    if (token.expiresAt <= Math.floor(Date.now() / 1000)) return reply(401, { error: 'OAUTH_EXCHANGE_REJECTED' });
    if (input.version === 2 && connections.enabled) {
      try { return connections.startApproval(token); }
      catch { return reply(503, { error: 'STORAGE_UNAVAILABLE' }); }
    }
    return reply(200, { numbers: [{ number: config.fromNumber, accessCode: issuePhoneGrant(config, token.expiresAt), expiresAt: token.expiresAt }] });
  }

  return function handle({ method, path, headers, body }) {
    const separator = path.indexOf('?');
    const route = separator < 0 ? path : path.slice(0, separator);
    const action = route.startsWith(`${PREFIX}/`) ? route.slice(PREFIX.length + 1) : '';
    const methods = { authorize: 'GET', callback: 'GET', exchange: 'POST', confirm: 'POST', renew: 'POST', connection: 'DELETE' };
    if (!Object.hasOwn(methods, action)) return null;
    if (method !== methods[action]) return reply(404, { error: 'NOT_FOUND' });
    if (!oauth) return reply(503, { error: 'OAUTH_NOT_CONFIGURED' });
    if (['confirm', 'renew', 'connection'].includes(action)) {
      if (separator >= 0) return invalid();
      if (body.length > 8192) return reply(413, { error: 'TOO_LARGE' });
      return Promise.resolve().then(() => connections.handle(action, headers, body, renewProvider, providerAllowsNumber))
        .catch(() => reply(503, { error: 'STORAGE_UNAVAILABLE' }));
    }
    if (action === 'exchange') {
      if (separator >= 0) return invalid();
      if (activeExchanges >= MAX_SIMULTANEOUS_EXCHANGES) return reply(429, { error: 'RATE_LIMIT' });
      activeExchanges += 1;
      return exchange(body).catch(() => reply(502, { error: 'OAUTH_PROVIDER_UNAVAILABLE' })).finally(() => { activeExchanges -= 1; });
    }
    if (path.length > 4096) return invalid();
    const params = new URLSearchParams(separator < 0 ? '' : path.slice(separator + 1));
    const state = only(params, 'state');
    if (!valid(STATE, state)) return invalid();
    if (action === 'authorize') {
      const challenge = only(params, 'code_challenge');
      if (!valid(CHALLENGE, challenge)) return invalid();
      const url = new URL(AUTHORIZE);
      url.search = new URLSearchParams({ response_type: 'code', client_id: oauth.clientID, redirect_uri: redirectURI,
        scope: SCOPE, state, code_challenge: challenge, code_challenge_method: 'S256' }).toString();
      return redirect(url);
    }
    const code = only(params, 'code');
    const error = only(params, 'error');
    const url = new URL(FIELVIO_PHONE_STATE.test(state) ? FIELVIO_PHONE_CALLBACK : CAPTIONVOX_CALLBACK);
    url.searchParams.set('state', state);
    if (valid(CODE, code) && !params.has('error')) url.searchParams.set('code', code);
    else if (error && !params.has('code')) url.searchParams.set('error', OAUTH_ERRORS.has(error) ? error : 'server_error');
    else return invalid();
    return redirect(url);
  };
}
