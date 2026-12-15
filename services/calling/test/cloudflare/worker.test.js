import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash, randomUUID } from 'node:crypto';
import { workerFixture, eventually } from './worker-fixture.js';

test('workerd authenticates config and both WebSocket routes without exposing provider secrets', async t => {
  const f = await workerFixture(t);
  assert.equal((await f.request('/v1/calls/config')).status, 401);
  assert.deepEqual(await (await f.request('/v1/calls/config', { headers: f.auth })).json(), { configured: true, fromNumber: '+48111222333' });
  assert.equal((await f.upgrade('/v1/calls/socket')).status, 401);
  assert.equal((await f.upgrade('/v1/telnyx/media?session=unknown')).status, 401);
  assert.equal(f.calls.length, 0);
});

test('EU destination policy admits Spain but blocks a valid non-EU number before Telnyx', async t => {
  const f = await workerFixture(t, { CALLS_DESTINATION_POLICY: 'eu' });
  const response = await f.request('/v1/calls/config', { headers: f.auth });
  assert.deepEqual(await response.json(), { configured: true, fromNumber: '+48111222333', destinationPolicy: 'eu' });

  const rejected = await f.phone();
  f.start(rejected, randomUUID(), '+447400123456');
  await eventually(() => rejected.messages.some(message => message.code === 'DESTINATION_NOT_ALLOWED'));
  assert.equal(f.providerRequests.length, 0);

  const phone = await f.phone();
  f.start(phone, randomUUID(), '+34612345678');
  await eventually(() => f.calls.length === 1);
  assert.equal(f.calls[0].body.to, '+34612345678');
  phone.send(JSON.stringify({ type: 'stop' }));
  await eventually(() => phone.messages.some(message => message.state === 'ended' && message.terminationConfirmed));
});

const oauthBindings = {
  TELNYX_OAUTH_CLIENT_ID: 'fixture-client-id', TELNYX_OAUTH_CLIENT_SECRET: 'fixture-client-secret',
  TELNYX_OAUTH_NUMBER_ID: 'fixture-number', CALLS_OAUTH_SIGNING_KEY: 'a'.repeat(64)
};
const verifier = 'v'.repeat(43);
const challenge = createHash('sha256').update(verifier).digest('base64url');
const oauthState = 's'.repeat(43);
const oauthPath = '/v1/calls/telnyx';
const exchange = (f, values = { code: 'fixture-code', codeVerifier: verifier }) => f.request(`${oauthPath}/exchange`, {
  method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify(values)
});

function oauthFixture(path, body, { numberStatus = 'active', applicationStatus = true } = {}) {
  if (path === '/v2/oauth/token' && body?.code === 'fixture-code' && body?.code_verifier === verifier) {
    return Response.json({ token_type: 'Bearer', access_token: 'fixture-delegated-token', expires_in: 90, refresh_token: 'fixture-refresh-token' });
  }
  if (path === '/v2/oauth/token') return Response.json({ error: 'invalid_grant' }, { status: 400 });
  if (path === '/v2/phone_numbers/fixture-number') {
    return Response.json({ data: { id: 'fixture-number', phone_number: '+48111222333', status: numberStatus, connection_id: 'separate-inbound-connection' } });
  }
  if (path === '/v2/call_control_applications/fixture-connection') {
    return Response.json({ data: { id: 'fixture-connection', active: applicationStatus, outbound: { outbound_voice_profile_id: 'fixture-profile' } } });
  }
  throw new Error('Unexpected OAuth fixture route');
}

test('Telnyx OAuth redirects only to the configured provider and fixed app callback', async t => {
  const f = await workerFixture(t, oauthBindings);
  const start = await f.request(`${oauthPath}/authorize?state=${oauthState}&code_challenge=${challenge}&redirect_uri=https://untrusted.example`, { redirect: 'manual' });
  assert.equal(start.status, 302);
  const provider = new URL(start.headers.get('location'));
  assert.equal(provider.origin + provider.pathname, 'https://api.telnyx.com/v2/oauth/authorize');
  assert.deepEqual(Object.fromEntries(provider.searchParams), {
    response_type: 'code', client_id: 'fixture-client-id', redirect_uri: 'https://calls.example/v1/calls/telnyx/callback',
    scope: 'numbers.read voice.read', state: oauthState, code_challenge: challenge, code_challenge_method: 'S256'
  });
  const callback = await f.request(`${oauthPath}/callback?code=fixture-code&state=${oauthState}`, { redirect: 'manual' });
  assert.equal(callback.headers.get('location'), `captionvox-telnyx://oauth/callback?state=${oauthState}&code=fixture-code`);
  assert.equal(callback.headers.get('cache-control'), 'no-store');
  const denied = await f.request(`${oauthPath}/callback?error=access_denied&error_description=provider-private&state=${oauthState}`, { redirect: 'manual' });
  assert.equal(denied.headers.get('location'), `captionvox-telnyx://oauth/callback?state=${oauthState}&error=access_denied`);
  assert.equal((await f.request(`${oauthPath}/callback?code=fixture-code`, { redirect: 'manual' })).status, 400);
  assert.equal(f.providerRequests.length, 0);
});

test('Telnyx OAuth routes a FielvioPhone state to its own fixed callback', async t => {
  const f = await workerFixture(t, oauthBindings);
  const state = `fp_${'a'.repeat(43)}`;
  const start = await f.request(`${oauthPath}/authorize?state=${state}&code_challenge=${challenge}`, { redirect: 'manual' });
  assert.equal(new URL(start.headers.get('location')).searchParams.get('state'), state);
  for (const payload of ['code=fixture-code', 'error=access_denied']) {
    const result = await f.request(`${oauthPath}/callback?${payload}&state=${state}&redirect_uri=https://untrusted.example`, { redirect: 'manual' });
    assert.equal(result.status, 302);
    assert.equal(result.headers.get('location'), `fielvio-phone-telnyx://oauth/callback?state=${state}&${payload}`);
  }
  assert.equal(f.providerRequests.length, 0);
});

test('Telnyx OAuth verifies the delegated account and issues only scoped phone access', async t => {
  const f = await workerFixture(t, oauthBindings);
  f.behavior.oauth = oauthFixture;
  const response = await exchange(f);
  assert.equal(response.status, 200);
  const { numbers: [entry] } = await response.json();
  assert.deepEqual(Object.keys(entry).sort(), ['accessCode', 'expiresAt', 'number']);
  assert.equal(entry.number, '+48111222333');
  assert.ok(entry.expiresAt > Date.now() / 1000 && entry.expiresAt <= Math.floor(Date.now() / 1000) + 90);
  assert.notEqual(`Bearer ${entry.accessCode}`, f.auth.authorization);
  assert.ok(!entry.accessCode.includes('fixture-'));
  assert.equal(f.oauthRequests[0].path, '/v2/oauth/token');
  assert.equal(f.oauthRequests[0].authorization, `Basic ${Buffer.from('fixture-client-id:fixture-client-secret').toString('base64')}`);
  assert.equal(f.oauthRequests[0].body.redirect_uri, 'https://calls.example/v1/calls/telnyx/callback');
  for (const request of f.oauthRequests.slice(1)) assert.equal(request.authorization, 'Bearer fixture-delegated-token');
  assert.equal(f.oauthRequests.length, 3);
  const auth = { authorization: `Bearer ${entry.accessCode}` };
  assert.deepEqual(await (await f.request('/v1/calls/config', { headers: auth })).json(), { configured: true, fromNumber: entry.number });
  assert.equal((await f.request('/v1/calls/config', { headers: { authorization: `${auth.authorization}tampered` } })).status, 401);
  const phone = await f.phone(auth);
  f.start(phone, randomUUID(), '+48123456789');
  await eventually(() => phone.messages.some(m => m.code === 'DESTINATION_NOT_ALLOWED'));
  assert.equal(f.calls.length, 0);
  const permitted = await f.phone(auth);
  f.start(permitted);
  const call = await eventually(() => f.calls[0]);
  assert.equal(call.body.from, entry.number);
  assert.equal(call.body.connection_id, 'fixture-connection');
  permitted.send(JSON.stringify({ type: 'stop' }));
  await eventually(() => permitted.messages.some(m => m.state === 'ended' && m.terminationConfirmed));
  assert.deepEqual(f.hangups, [call.id]);
  await f.restart({ bindings: { CALLS_OAUTH_SIGNING_KEY: 'b'.repeat(64) } });
  assert.equal((await f.upgrade('/v1/calls/socket', auth)).status, 401);
});

const renewableBindings = { ...oauthBindings, CALLS_OAUTH_REFRESH_KEY: 'b'.repeat(64) };
const bearer = token => ({ authorization: `Bearer ${token}` });
const connectionRequest = (f, action, token, body) => f.request(`${oauthPath}/${action}`, {
  method: action === 'connection' ? 'DELETE' : 'POST', headers: bearer(token),
  ...(body === undefined ? {} : { body: JSON.stringify(body) })
});
const renewableExchange = f => exchange(f, { version: 2, code: 'fixture-code', codeVerifier: verifier });

test('a v2 preference uses one OAuth exchange and a signed v1 access code when refresh storage is disabled', async t => {
  const f = await workerFixture(t, oauthBindings);
  f.behavior.oauth = oauthFixture;
  const response = await renewableExchange(f);
  assert.equal(response.status, 200);
  const exchangeResult = await response.json();
  assert.deepEqual(Object.keys(exchangeResult), ['numbers']);
  const [entry] = exchangeResult.numbers;
  assert.deepEqual(Object.keys(entry).sort(), ['accessCode', 'expiresAt', 'number']);
  assert.match(entry.accessCode, /^cvx1\./);
  assert.deepEqual(f.oauthRequests.map(request => request.path).sort(), [
    '/v2/call_control_applications/fixture-connection', '/v2/oauth/token', '/v2/phone_numbers/fixture-number'
  ]);
  assert.deepEqual(await f.connectionRows(), []);
  assert.deepEqual(await (await f.request('/v1/calls/config', { headers: bearer(entry.accessCode) })).json(),
    { configured: true, fromNumber: entry.number });
  assert.equal((await connectionRequest(f, 'renew', entry.accessCode)).status, 503);
});

test('renewable approval requires number confirmation and disconnect fences an open idle socket', async t => {
  const f = await workerFixture(t, renewableBindings);
  f.behavior.oauth = oauthFixture;
  const exchangeResponse = await renewableExchange(f);
  assert.equal(exchangeResponse.status, 200);
  const initial = await exchangeResponse.json();
  assert.deepEqual(initial.numbers, [{ number: '+48111222333' }]);
  assert.match(initial.connectionToken, /^fp2_[A-Za-z0-9_-]{43}$/);
  assert.ok(Number.isSafeInteger(initial.selectionExpiresAt) && initial.selectionExpiresAt > Date.now() / 1000);
  const token = initial.connectionToken;
  await eventually(async () => (await f.connectionRows()).length === 1);
  const [pending] = await f.connectionRows();
  assert.equal(pending.retained_until, initial.selectionExpiresAt);
  assert.equal((await f.request('/v1/calls/config', { headers: bearer(token) })).status, 401);
  assert.equal((await f.upgrade('/v1/calls/socket', bearer(token))).status, 401);
  assert.equal((await connectionRequest(f, 'confirm', token, { number: '+48111222444' })).status, 400);
  const correct = { number: initial.numbers[0].number };
  const first = await connectionRequest(f, 'confirm', token, correct);
  assert.equal(first.status, 200);
  const confirmation = await first.json();
  assert.equal(confirmation.fromNumber, correct.number);
  assert.ok(Number.isSafeInteger(confirmation.expiresAt));
  assert.deepEqual(await (await connectionRequest(f, 'confirm', token, correct)).json(), confirmation);
  await f.restart();
  assert.equal((await f.request('/v1/calls/config', { headers: bearer(token) })).status, 200);
  const phone = await f.phone(bearer(token));
  assert.equal((await connectionRequest(f, 'connection', token)).status, 204);
  assert.equal((await connectionRequest(f, 'connection', token)).status, 204);
  assert.equal((await f.upgrade('/v1/calls/socket', bearer(token))).status, 401);
  f.start(phone);
  await eventually(() => phone.messages.some(m => m.type === 'error' && m.code === 'UNAUTHORIZED'));
  assert.equal(f.calls.length, 0);
});

test('renewal shares one provider rotation and persists the rotated credential through restart', async t => {
  const f = await workerFixture(t, renewableBindings);
  const rotatedTokens = { 'fixture-refresh-token': 'fixture-refresh-next', 'fixture-refresh-next': 'fixture-refresh-final' };
  f.behavior.oauth = async (path, body) => {
    if (path === '/v2/oauth/token' && body?.grant_type === 'refresh_token') {
      await new Promise(resolve => setTimeout(resolve, 50));
      const replacement = rotatedTokens[body.refresh_token];
      return replacement ? Response.json({ token_type: 'Bearer', access_token: 'fixture-delegated-token', expires_in: 180, refresh_token: replacement })
        : Response.json({ error: 'invalid_grant' }, { status: 400 });
    }
    return oauthFixture(path, body);
  };
  const { connectionToken: token } = await (await renewableExchange(f)).json();
  const correct = { number: '+48111222333' };
  assert.equal((await connectionRequest(f, 'confirm', token, correct)).status, 200);
  const responses = await Promise.all([connectionRequest(f, 'renew', token), connectionRequest(f, 'renew', token)]);
  assert.deepEqual(responses.map(res => res.status), [200, 200]);
  assert.deepEqual(await responses[0].json(), await responses[1].json());
  assert.deepEqual(f.oauthRequests.filter(r => r.body?.grant_type === 'refresh_token').map(r => r.body.refresh_token), ['fixture-refresh-token']);
  await f.restart();
  const [stored] = await f.connectionRows();
  assert.match(stored.connection_id, /^[a-f0-9]{64}$/);
  const serialized = JSON.stringify(stored);
  for (const secret of [token, 'fixture-refresh-token', 'fixture-refresh-next', 'fixture-delegated-token']) {
    assert.ok(!serialized.includes(secret));
  }
  assert.ok(stored.retained_until > Date.now() / 1000 + (29 * 86400));
  const second = await connectionRequest(f, 'renew', token);
  assert.equal(second.status, 200);
  assert.deepEqual(f.oauthRequests.filter(r => r.body?.grant_type === 'refresh_token').map(r => r.body.refresh_token), ['fixture-refresh-token', 'fixture-refresh-next']);
});

test('v2 approval preserves early calling without refresh and returns reauthorization after expiry', async t => {
  const f = await workerFixture(t, renewableBindings);
  f.behavior.oauth = (path, body) => path === '/v2/oauth/token'
    ? Response.json({ token_type: 'Bearer', access_token: 'fixture-delegated-token', expires_in: 3 })
    : oauthFixture(path, body);
  const { connectionToken: token } = await (await renewableExchange(f)).json();
  const confirmation = await connectionRequest(f, 'confirm', token, { number: '+48111222333' });
  assert.equal(confirmation.status, 200);
  const original = await confirmation.json();
  assert.deepEqual(await (await connectionRequest(f, 'renew', token)).json(), original);
  await eventually(async () => (await f.request('/v1/calls/config', { headers: bearer(token) })).status === 401);
  const expired = await connectionRequest(f, 'renew', token);
  assert.equal(expired.status, 409);
  assert.deepEqual(await expired.json(), { error: 'TELNYX_REAUTH_REQUIRED' });
  assert.equal(f.oauthRequests.filter(r => r.body?.grant_type === 'refresh_token').length, 0);
});

test('v2 renewal preserves a rotation across a temporary provider error and drops ineligible numbers', async t => {
  const f = await workerFixture(t, renewableBindings);
  let availability = 'active', refreshes = 0;
  f.behavior.oauth = (path, body) => {
    if (path === '/v2/oauth/token' && body?.grant_type === 'refresh_token') {
      assert.equal(body.refresh_token, refreshes === 0 ? 'fixture-refresh-token' : 'fixture-refresh-new');
      refreshes += 1;
      return Response.json({ token_type: 'Bearer', access_token: 'fixture-delegated-token-renewed', expires_in: 120,
        refresh_token: 'fixture-refresh-new' });
    }
    if (path.startsWith('/v2/phone_numbers/') && availability === 'temporary') return new Response(null, { status: 503 });
    return oauthFixture(path, body, { numberStatus: availability });
  };
  const { connectionToken: token } = await (await renewableExchange(f)).json();
  assert.equal((await connectionRequest(f, 'confirm', token, { number: '+48111222333' })).status, 200);
  availability = 'temporary';
  const temporary = await connectionRequest(f, 'renew', token);
  assert.equal(temporary.status, 502);
  assert.deepEqual(await temporary.json(), { error: 'OAUTH_PROVIDER_UNAVAILABLE' });
  assert.equal((await f.request('/v1/calls/config', { headers: bearer(token) })).status, 200);
  availability = 'port_pending';
  const permanent = await connectionRequest(f, 'renew', token);
  assert.equal(permanent.status, 409);
  assert.deepEqual(await permanent.json(), { error: 'TELNYX_REAUTH_REQUIRED' });
  assert.equal((await f.request('/v1/calls/config', { headers: bearer(token) })).status, 401);
  assert.equal(refreshes, 2);
});

test('v2 disconnect during renewal prevents a stale provider response from restoring the grant', async t => {
  const f = await workerFixture(t, renewableBindings);
  let begun = false;
  const { promise: holdRefresh, resolve: releaseRefresh } = Promise.withResolvers();
  f.behavior.oauth = async (path, body) => {
    if (path === '/v2/oauth/token' && body?.grant_type === 'refresh_token') {
      begun = true;
      await holdRefresh;
      return Response.json({ token_type: 'Bearer', access_token: 'fixture-delegated-token', expires_in: 120, refresh_token: 'fixture-refresh-new' });
    }
    return oauthFixture(path, body);
  };
  const { connectionToken: token } = await (await renewableExchange(f)).json();
  assert.equal((await connectionRequest(f, 'confirm', token, { number: '+48111222333' })).status, 200);
  const renewal = connectionRequest(f, 'renew', token);
  try {
    await eventually(() => begun);
    assert.equal((await connectionRequest(f, 'connection', token)).status, 204);
  } finally { releaseRefresh(); }
  assert.equal((await renewal).status, 401);
  assert.equal((await f.request('/v1/calls/config', { headers: bearer(token) })).status, 401);
  await f.restart();
  assert.deepEqual(await f.connectionRows(), []);
});

test('expired pending Telnyx approval is purged and cannot be confirmed', async t => {
  const f = await workerFixture(t, renewableBindings);
  f.behavior.oauth = (path, body) => path === '/v2/oauth/token'
    ? Response.json({ token_type: 'Bearer', access_token: 'fixture-delegated-token', expires_in: 3, refresh_token: 'fixture-refresh-token' })
    : oauthFixture(path, body);
  const { connectionToken: token, selectionExpiresAt } = await (await renewableExchange(f)).json();
  assert.ok(selectionExpiresAt <= Math.floor(Date.now() / 1000) + 3);
  assert.equal((await f.connectionRows()).length, 1);
  await eventually(async () => (await f.connectionRows()).length === 0);
  assert.equal((await connectionRequest(f, 'confirm', token, { number: '+48111222333' })).status, 401);
  assert.equal((await f.upgrade('/v1/calls/socket', bearer(token))).status, 401);
});

test('Telnyx OAuth fails closed on absent bindings, invalid exchange, inactive caller or wrong account', async t => {
  const unconfigured = await workerFixture(t, { ...oauthBindings, CALLS_OAUTH_SIGNING_KEY: '' });
  assert.equal((await exchange(unconfigured)).status, 503);
  assert.equal((await renewableExchange(unconfigured)).status, 503);
  assert.equal(unconfigured.providerRequests.length, 0);
  const f = await workerFixture(t, oauthBindings);
  f.behavior.oauth = (path, body) => oauthFixture(path, body, { numberStatus: 'port_pending' });
  assert.equal((await exchange(f, { code: 'fixture-code', codeVerifier: 'bad' })).status, 400);
  assert.equal(f.providerRequests.length, 0);
  const unavailable = await renewableExchange(f);
  assert.equal(unavailable.status, 200);
  assert.deepEqual(await unavailable.json(), { numbers: [] });
  assert.equal((await exchange(f, { code: 'bad-code', codeVerifier: verifier })).status, 401);
  assert.deepEqual(await (await exchange(f)).json(), { numbers: [] });
  f.behavior.oauth = (path, body) => path.startsWith('/v2/call_control_applications/') ? Response.json({}, { status: 404 }) : oauthFixture(path, body);
  assert.deepEqual(await (await exchange(f)).json(), { numbers: [] });
  assert.equal(f.calls.length, 0);
});

test('workerd DO bridges signed Telnyx PCMU both ways and confirms stop after carrier ack', async t => {
  const f = await workerFixture(t); const phone = await f.phone(); f.start(phone);
  await eventually(() => f.calls.length === 1); const call = f.calls[0];
  assert.equal(call.body.stream_track, 'inbound_track');
  const media = await f.media(call);
  assert.equal((await f.webhook(call, 'call.answered')).status, 200);
  await eventually(() => phone.messages.some(m => m.state === 'connected'));
  media.send(JSON.stringify({ event: 'media', stream_id: 'test-stream', media: { track: 'inbound', chunk: '1', payload: Buffer.alloc(160, 255).toString('base64') } }));
  const received = await eventually(() => phone.messages.find(m => m.type === 'audio'));
  assert.deepEqual(Buffer.from(received.payload, 'base64'), Buffer.alloc(960));
  phone.send(JSON.stringify({ type: 'audio', payload: Buffer.alloc(960).toString('base64') }));
  const outgoing = await eventually(() => media.messages.find(m => m.event === 'media'));
  assert.equal(Buffer.from(outgoing.media.payload, 'base64').length, 160);
  phone.send(JSON.stringify({ type: 'stop' }));
  const ended = await eventually(() => phone.messages.find(m => m.state === 'ended'));
  assert.equal(ended.terminationConfirmed, true);
  assert.equal(f.hangups[0], call.id);
});

test('workerd forwards eleven valid inbound frames arriving in one burst', async t => {
  const f = await workerFixture(t); const phone = await f.phone(); f.start(phone);
  await eventually(() => f.calls.length === 1); const call = f.calls[0];
  const media = await f.media(call);
  assert.equal((await f.webhook(call, 'call.answered')).status, 200);
  await eventually(() => phone.messages.some(m => m.state === 'connected'));

  for (const chunk of [2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 1]) {
    media.send(JSON.stringify({ event: 'media', stream_id: 'test-stream', media: {
      track: 'inbound', chunk: String(chunk), payload: Buffer.alloc(160, chunk === 1 ? 255 : 128).toString('base64')
    } }));
  }
  await eventually(() => phone.messages.some(m => m.type === 'error') ||
    phone.messages.filter(m => m.type === 'audio').length >= 11);
  assert.equal(phone.messages.find(m => m.type === 'error')?.code, undefined);
  const audio = phone.messages.filter(m => m.type === 'audio');
  assert.equal(audio.length, 11);
  const pcm = audio.map(frame => Buffer.from(frame.payload, 'base64'));
  assert.deepEqual(pcm[0], Buffer.alloc(960));
  for (const frame of pcm.slice(1)) {
    assert.equal(frame.length, 960);
    assert.ok(frame.some(byte => byte !== 0));
  }
  assert.equal(f.hangups.length, 0);

  phone.send(JSON.stringify({ type: 'stop' }));
  const ended = await eventually(() => phone.messages.find(m => m.state === 'ended'));
  assert.equal(ended.terminationConfirmed, true);
  assert.deepEqual(Object.keys(ended.mediaDiagnostics).sort(),
    ['carrierInputFrames', 'carrierOutputActiveFrames', 'carrierOutputFrames', 'earlyFlushes', 'maxReorderDelayMs',
      'phoneInputActiveFrames', 'phoneInputFrames', 'reorderHighWater']);
  assert.ok(ended.mediaDiagnostics.reorderHighWater > 0 && ended.mediaDiagnostics.reorderHighWater <= 10);
  assert.ok(Number.isSafeInteger(ended.mediaDiagnostics.earlyFlushes) && ended.mediaDiagnostics.earlyFlushes >= 0);
  assert.ok(Number.isFinite(ended.mediaDiagnostics.maxReorderDelayMs) && ended.mediaDiagnostics.maxReorderDelayMs >= 0);
  assert.deepEqual(f.hangups, [call.id]);
});

for (const { reason, streamID, payload } of [
  { reason: 'STREAM_MISMATCH', streamID: 'unrelated-stream', payload: Buffer.alloc(160, 255).toString('base64') },
  { reason: 'INVALID_PAYLOAD', streamID: 'test-stream', payload: 'private-payload-marker!' }
]) test(`workerd rejects ${reason} with allowlisted diagnostics`, async t => {
  const f = await workerFixture(t);
  const phone = await f.phone(); f.start(phone);
  const call = await eventually(() => f.calls[0]);
  const media = await f.media(call);
  assert.equal((await f.webhook(call, 'call.answered')).status, 200);
  await eventually(() => phone.messages.some(m => m.state === 'connected'));

  const message = JSON.stringify({ event: 'media', stream_id: streamID, media: { track: 'inbound', chunk: '1', payload } });
  media.send(message);
  const ended = await eventually(() => phone.messages.find(m => m.state === 'ended'));
  const errors = phone.messages.filter(m => m.type === 'error');
  assert.equal(errors.length, 1);
  const [error] = errors;
  assert.deepEqual(Object.keys(error).sort(), ['code', 'diagnostic', 'type']);
  assert.equal(error.code, 'INVALID_PROVIDER_MEDIA');
  assert.deepEqual(Object.keys(error.diagnostic).sort(), ['frameBytes', 'messagesInWindow', 'reason', 'reorderDelayMs', 'reorderDepth']);
  assert.equal(error.diagnostic.reason, reason);
  assert.equal(error.diagnostic.frameBytes, Buffer.byteLength(message));
  assert.ok(Number.isSafeInteger(error.diagnostic.messagesInWindow) && error.diagnostic.messagesInWindow > 0);
  assert.equal(error.diagnostic.reorderDepth, 0);
  assert.equal(error.diagnostic.reorderDelayMs, 0);
  assert.equal(ended.terminationConfirmed, true);
  assert.deepEqual(f.hangups, [call.id]);
  assert.ok(!phone.messages.some(m => m.type === 'audio'));
});

test('workerd accepts signed remote hangup after stopping the media stream', async t => {
  const f = await workerFixture(t); const phone = await f.phone(); f.start(phone);
  await eventually(() => f.calls.length === 1); const call = f.calls[0];
  const media = await f.media(call);
  assert.equal((await f.webhook(call, 'call.answered')).status, 200);
  await eventually(() => phone.messages.some(m => m.state === 'connected'));
  media.send(JSON.stringify({ event: 'stop', stream_id: 'test-stream' }));
  await eventually(() => media.messages.some(m => m.event === 'clear'));
  assert.equal((await f.webhook(call, 'streaming.stopped')).status, 200);
  assert.equal((await f.webhook(call, 'call.hangup')).status, 200);
  const ended = await eventually(() => phone.messages.find(m => m.state === 'ended'));
  assert.equal(ended.terminationConfirmed, true);
  assert.ok(!phone.messages.some(m => m.type === 'error'));
  assert.equal(f.hangups.length, 0);
});

test('DO SQLite reservation survives workerd restart and refuses redial', async t => {
  const f = await workerFixture(t); const phone = await f.phone(); const id = f.start(phone);
  await eventually(() => f.calls.length === 1);
  phone.send(JSON.stringify({ type: 'stop' }));
  await eventually(() => phone.messages.some(m => m.state === 'ended'));
  await f.restart();
  const next = await f.phone(); f.start(next, id);
  await eventually(() => next.messages.some(m => m.code === 'REQUEST_ALREADY_USED'));
  assert.equal(f.calls.length, 1);
});

test('worker rejects unknown destination and invalid signatures, and closes on wrong stream ownership', async t => {
  const f = await workerFixture(t); const blocked = await f.phone(); f.start(blocked, randomUUID(), '+48123456789');
  await eventually(() => blocked.messages.some(m => m.code === 'DESTINATION_NOT_ALLOWED'));
  assert.equal(f.calls.length, 0);
  const phone = await f.phone(); f.start(phone); await eventually(() => f.calls.length === 1);
  const call = f.calls[0];
  assert.equal((await f.webhook(call, 'call.answered', false)).status, 401);
  await f.media(call, 'v3:unrelated');
  const ended = await eventually(() => phone.messages.find(m => m.state === 'ended'));
  assert.equal(ended.terminationConfirmed, true);
  assert.deepEqual(f.hangups, [call.id]);
});

test('worker phone disconnect terminates the owned PSTN leg', async t => {
  const f = await workerFixture(t); const phone = await f.phone(); f.start(phone); await eventually(() => f.calls.length === 1);
  phone.close(1000);
  await eventually(() => f.hangups.length === 1);
  assert.equal(f.hangups[0], f.calls[0].id);
});

test('worker deploys without provider secrets and stays closed', async t => {
  const f = await workerFixture(t, { TELNYX_API_KEY: '' });
  assert.equal((await f.request('/v1/calls/config')).status, 401);
  assert.deepEqual(await (await f.request('/v1/calls/config', { headers: f.auth })).json(), { configured: false });
  assert.equal((await f.upgrade('/v1/calls/socket', f.auth)).status, 503);
  assert.equal(f.calls.length, 0);
});

test('SQL reservation is on disk before provider can acknowledge dial', async t => {
  const f = await workerFixture(t); let release;
  f.behavior.holdDial = new Promise(resolve => { release = resolve; });
  const phone = await f.phone(); const requestID = f.start(phone);
  await eventually(() => f.calls.length === 1);
  const rows = await f.records();
  assert.equal(rows.length, 1);
  assert.equal(rows[0].requestID, requestID);
  assert.equal(rows[0].callID, null);
  assert.equal(rows[0].hangupAcknowledged, false);
  assert.equal(JSON.stringify(rows).includes('+48111222444'), false);
  release();
  await eventually(() => phone.messages.some(m => m.state === 'ringing'));
});

test('workerd restart recovers an unconfirmed leg from SQLite and never repeats dial', async t => {
  const f = await workerFixture(t); f.behavior.hangupBody = {};
  const phone = await f.phone(); const id = f.start(phone);
  await eventually(() => phone.messages.some(m => m.state === 'ringing'));
  phone.send(JSON.stringify({ type: 'stop' }));
  const ended = await eventually(() => phone.messages.find(m => m.state === 'ended'));
  assert.equal(ended.terminationConfirmed, false);
  assert.ok(phone.messages.some(m => m.code === 'HANGUP_UNCONFIRMED'));
  assert.equal((await f.records())[0].hangupAcknowledged, false);
  f.behavior.hangupBody = { data: { result: 'ok' } };
  await f.restart({ mapRecords: rows => rows.map(row => ({ ...row, recoveryAfter: 0 })) });
  await eventually(async () => (await (await f.request('/v1/calls/config', { headers: f.auth })).json()).configured);
  const next = await f.phone(); f.start(next, id);
  await eventually(() => next.messages.some(m => m.code === 'REQUEST_ALREADY_USED'));
  assert.equal(f.calls.length, 1);
  assert.deepEqual(f.hangups, [f.calls[0].id, f.calls[0].id]);
  assert.equal((await f.records())[0].hangupAcknowledged, true);
});

test('workerd does not follow provider redirects or retry an uncertain dial', async t => {
  const f = await workerFixture(t); f.behavior.redirectDial = true;
  const phone = await f.phone(); f.start(phone);
  await eventually(() => phone.messages.some(m => m.code === 'DIAL_UNCERTAIN'));
  assert.equal(f.calls.length, 1);
  const next = await f.phone(); f.start(next);
  await eventually(() => next.messages.some(m => m.code === 'CALL_BUSY'));
  assert.equal(f.calls.length, 1);
  assert.deepEqual(f.providerRequests, ['https://api.telnyx.com/v2/calls']);
});

test('workerd rejects oversized phone frames before accepting audio', async t => {
  const f = await workerFixture(t); const phone = await f.phone(); f.start(phone);
  await eventually(() => phone.messages.some(m => m.state === 'ringing'));
  phone.send(JSON.stringify({ type: 'audio', payload: 'A'.repeat(17000) }));
  await eventually(() => phone.messages.some(m => m.code === 'INVALID_MESSAGE'));
  assert.equal(f.hangups.length, 1);
});

test('abrupt workerd disposal recovers the active persisted carrier leg on next startup', async t => {
  const f = await workerFixture(t); const phone = await f.phone(); const id = f.start(phone);
  await eventually(() => phone.messages.some(m => m.state === 'ringing'));
  assert.equal((await f.records())[0].ended, false);
  await f.restart({ crash: true });
  await eventually(async () => (await (await f.request('/v1/calls/config', { headers: f.auth })).json()).configured);
  const next = await f.phone(); f.start(next, id);
  await eventually(() => next.messages.some(m => m.code === 'REQUEST_ALREADY_USED'));
  assert.equal(f.calls.length, 1);
  assert.deepEqual(f.hangups, [f.calls[0].id]);
  assert.equal((await f.records())[0].hangupAcknowledged, true);
});

test('workerd requires the exact signed stream URL and enforces per-socket rate limits', async t => {
  const f = await workerFixture(t); const phone = await f.phone(); const id = f.start(phone);
  await eventually(() => phone.messages.some(m => m.state === 'ringing'));
  const call = f.calls[0], url = new URL(call.body.stream_url);
  assert.equal((await f.upgrade(url.pathname + url.search, f.signed(call.body.stream_url + '&extra=1'))).status, 401);
  for (let i = 0; i < 121; i++) f.start(phone, id);
  await eventually(() => phone.messages.some(m => m.code === 'RATE_LIMIT'));
  assert.equal(f.calls.length, 1);
  assert.deepEqual(f.hangups, [call.id]);
});

test('workerd setup timer terminates an unanswered leg without a follow-up request', async t => {
  const f = await workerFixture(t, { CALLS_SETUP_TIMEOUT_SECONDS: '10' });
  const phone = await f.phone(); f.start(phone);
  await eventually(() => phone.messages.some(m => m.state === 'ringing'));
  const ended = await eventually(() => phone.messages.find(m => m.state === 'ended'), 12000);
  assert.ok(phone.messages.some(m => m.code === 'CALL_SETUP_TIMEOUT'));
  assert.equal(ended.terminationConfirmed, true);
  assert.deepEqual(f.hangups, [f.calls[0].id]);
});

test('restart with reduced duration preserves the original provider lifetime and serves config during cleanup', async t => {
  const f = await workerFixture(t, { CALLS_MAX_DURATION_SECONDS: '3600' });
  f.behavior.hangupBody = {};
  const phone = await f.phone(); f.start(phone);
  await eventually(() => phone.messages.some(m => m.state === 'ringing'));
  phone.send(JSON.stringify({ type: 'stop' }));
  await eventually(() => phone.messages.some(m => m.state === 'ended'));
  const reserved = (await f.records())[0];
  assert.ok(reserved.expiresAt > reserved.createdAt + 3600000);
  f.behavior.hangupDelayMs = 1000;
  await f.restart({ bindings: { CALLS_MAX_DURATION_SECONDS: '30' }, mapRecords: rows => rows.map(row => ({ ...row, createdAt: row.createdAt - 120000, dialNotAfter: row.dialNotAfter - 120000, expiresAt: row.expiresAt - 120000, recoveryAfter: Math.max(0, row.recoveryAfter - 120000) })) });
  const response = await Promise.race([f.request('/v1/calls/config', { headers: f.auth }), new Promise((_, reject) => setTimeout(() => reject(new Error('config blocked by recovery')), 500))]);
  assert.deepEqual(await response.json(), { configured: false });
  assert.equal((await f.upgrade('/v1/calls/socket', f.auth)).status, 503);
  assert.equal(f.calls.length, 1);
  assert.equal((await f.records())[0].expiresAt, reserved.expiresAt - 120000);
});

for (const expired of [false, true]) test(`four ${expired ? 'expired' : 'live-window'} historical legs cannot block workerd startup`, async t => {
  const f = await workerFixture(t); const phone = await f.phone(); f.start(phone);
  await eventually(() => phone.messages.some(m => m.state === 'ringing'));
  phone.send(JSON.stringify({ type: 'stop' }));
  await eventually(() => phone.messages.some(m => m.state === 'ended'));
  f.behavior.hangupDelayMs = 9000; f.behavior.hangupBody = {};
  const before = f.hangups.length;
  await f.restart({ mapRecords: rows => Array.from({ length: 4 }, (_, i) => ({ ...rows[0], requestID: randomUUID(), callID: `v3:historical-${i}`, clientState: `state-${i}`, ended: false, hangupAcknowledged: false, recoveryAfter: 0,
    createdAt: Date.now() - (expired ? 4000000 : 10000), dialNotAfter: Date.now() - (expired ? 3900000 : 1000), expiresAt: Date.now() + (expired ? -1000 : 600000) })) });
  const response = await Promise.race([f.request('/v1/calls/config', { headers: f.auth }), new Promise((_, reject) => setTimeout(() => reject(new Error('config blocked by recovery')), 500))]);
  assert.equal((await response.json()).configured, expired);
  assert.ok(f.hangups.length - before <= 1);
  if (expired) assert.equal(f.hangups.length, before);
  else { await eventually(() => f.hangups.length === before + 1); assert.equal((await f.upgrade('/v1/calls/socket', f.auth)).status, 503); }
  assert.equal(f.calls.length, 1);
});

test('signed remote hangup can reconcile while background recovery is pending', async t => {
  const f = await workerFixture(t); const phone = await f.phone(); f.start(phone);
  await eventually(() => phone.messages.some(m => m.state === 'ringing'));
  const call = f.calls[0];
  await f.restart({ crash: true });
  // The restart may complete its first cleanup quickly; force an unresolved
  // record and a slow next attempt to exercise concurrent signed reconciliation.
  f.behavior.hangupDelayMs = 1000; f.behavior.hangupBody = {};
  await f.restart({ mapRecords: rows => rows.map(row => ({ ...row, ended: true, hangupAcknowledged: false, recoveryAfter: 0 })) });
  assert.equal((await (await f.request('/v1/calls/config', { headers: f.auth })).json()).configured, false);
  assert.equal((await f.webhook(call, 'call.hangup')).status, 200);
  assert.equal((await (await f.request('/v1/calls/config', { headers: f.auth })).json()).configured, true);
});

test('durable alarms continue bounded recovery to the next owned call', async t => {
  const f = await workerFixture(t); const phone = await f.phone(); f.start(phone);
  await eventually(() => phone.messages.some(m => m.state === 'ringing'));
  phone.send(JSON.stringify({ type: 'stop' }));
  await eventually(() => phone.messages.some(m => m.state === 'ended'));
  const before = f.hangups.length; f.behavior.hangupDelayMs = 30;
  await f.restart({ mapRecords: rows => Array.from({ length: 2 }, (_, i) => ({ ...rows[0], requestID: randomUUID(), callID: `v3:alarm-${i}`, clientState: `alarm-state-${i}`, ended: false, hangupAcknowledged: false, recoveryAfter: 0 })) });
  await f.request('/v1/calls/config', { headers: f.auth });
  await eventually(() => f.hangups.length === before + 2);
  await eventually(async () => (await (await f.request('/v1/calls/config', { headers: f.auth })).json()).configured);
  assert.deepEqual(f.hangups.slice(before), ['v3:alarm-0', 'v3:alarm-1']);
});
