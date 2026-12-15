import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash, randomBytes } from 'node:crypto';
import { eventually, workerFixture } from './worker-fixture.js';

async function connected(t, bindings) {
  const fixture = await workerFixture(t, bindings);
  const phone = await fixture.phone();
  const token = `fpc_${randomBytes(32).toString('base64url')}`;
  const recoveryTokenHash = createHash('sha256').update(token).digest('hex');
  const requestID = fixture.start(phone, undefined, undefined, { recoveryTokenHash });
  const path = `/v1/calls/sessions/${requestID}`;
  const headers = { authorization: `Bearer ${token}` };
  const call = await eventually(() => fixture.calls[0]);
  assert.equal((await fixture.webhook(call, 'call.answered')).status, 200);
  const answered = await eventually(() => phone.messages.find(m => m.answered === true));
  assert.equal(answered.state, 'preparing');
  assert.equal(answered.mediaAvailable, false);
  assert.equal((await fixture.webhook(call, 'call.initiated')).status, 200);
  const media = await fixture.media(call);
  const mediaReady = await eventually(() => phone.messages.find(m => m.state === 'connected'));
  const statesAfterAnswer = phone.messages.slice(phone.messages.indexOf(answered) + 1, phone.messages.indexOf(mediaReady));
  assert.ok(!statesAfterAnswer.some(m => m.state === 'ringing'));
  return { fixture, phone, media, call, path, headers, requestID, token };
}

test('answered call resumes on the same Telnyx leg and a late signed hangup repairs the receipt', async t => {
  const { fixture, phone, media, call, path, headers, token } = await connected(t);
  assert.equal(call.body.time_limit_secs, 14_400);
  assert.equal((await fixture.request(path)).status, 401);
  assert.equal((await fixture.request(path, { headers: fixture.auth })).status, 401);
  const journal = await fixture.records();
  assert.ok(!JSON.stringify(journal).includes(token));
  const detachedAt = Date.now();
  phone.close(1000);
  const deadline = await eventually(async () => (await fixture.records())[0].disconnectDeadline);
  assert.ok(deadline >= detachedAt + 60_000 && deadline <= Date.now() + 60_000);
  await fixture.webhook(call, 'call.initiated');
  assert.equal(fixture.hangups.length, 0);
  const resumed = await fixture.connect(`${path}/socket`, headers);
  assert.equal((await eventually(() => resumed.messages[0])).state, 'connected');
  assert.equal(fixture.calls.length, 1);
  const clearCount = () => media.messages.filter(m => m.event === 'clear').length;
  const cleared = await eventually(clearCount);
  const ending = await (await fixture.request(`${path}/end`, { headers, method: 'POST' })).json();
  assert.equal(ending.ending, true);
  await eventually(() => fixture.hangups.length === 1);
  assert.equal((await (await fixture.request(path, { headers })).json()).terminationConfirmed, undefined);
  await eventually(() => clearCount() >= cleared + 1);
  assert.equal(clearCount(), cleared + 1);
  await fixture.webhook(call, 'call.hangup');
  const ended = await (await fixture.request(path, { headers })).json();
  assert.equal(ended.state, 'ended');
  assert.equal(ended.terminationConfirmed, true);
  assert.equal(ended.endReason, 'LOCAL_END');
  assert.equal(fixture.hangups.length, 1);
});

test('provider media disconnect alone separates audio, then recovers without hangup or another dial', async t => {
  const { fixture, phone, media, call, path, headers } = await connected(t);
  media.close(1000);
  await eventually(() => phone.messages.some(m => m.state === 'connected' && m.mediaAvailable === false));
  assert.equal(fixture.hangups.length, 0);
  const replacement = await fixture.media(call);
  await eventually(() => phone.messages.at(-1)?.mediaAvailable === true);
  assert.equal(fixture.calls.length, 1);
  await fixture.webhook(call, 'call.hangup', true, { hangup_cause: 'normal_clearing', hangup_source: 'callee' });
  const ended = await (await fixture.request(path, { headers })).json();
  assert.equal(ended.terminationConfirmed, true);
  assert.equal(ended.endReason, 'REMOTE_END');
  assert.equal(fixture.hangups.length, 0);
  replacement.close(1000);
});

test('provider ending attributes a remote hangup only when supported by source and cause', async t => {
  for (const fields of [{ hangup_cause: 'normal_clearing', hangup_source: 'unknown' },
    { hangup_cause: 'network_out_of_order', hangup_source: 'callee' }]) {
    const { fixture, call, path, headers } = await connected(t);
    await fixture.webhook(call, 'call.hangup', true, fields);
    const ended = await (await fixture.request(path, { headers })).json();
    assert.equal(ended.terminationConfirmed, true);
    assert.equal(ended.endReason, 'PROVIDER_ENDED');
    assert.deepEqual(fixture.hangups, []);
  }
});

test('persisted 60-second phone deadline requests hangup after restart, and verified carrier status confirms it', async t => {
  const { fixture, call, path, headers } = await connected(t);
  fixture.behavior.callStatus = id => Response.json({ data: { call_control_id: id, is_alive: false, end_time: new Date().toISOString() } });
  await fixture.restart({ crash: true, mapRecords: rows => rows.map(row => ({ ...row, disconnectDeadline: Date.now() - 1 })) });
  const status = await eventually(async () => {
    const state = await (await fixture.request(path, { headers })).json();
    return state.terminationConfirmed === true ? state : undefined;
  });
  assert.equal(status.endReason, 'PHONE_DISCONNECTED');
  assert.deepEqual(fixture.hangups, [call.id]);
  assert.equal(fixture.calls.length, 1);
});

test('missing carrier status does not confirm an accepted command, even after restart', async t => {
  const { fixture, call, path, headers, requestID } = await connected(t);
  fixture.behavior.callStatus = () => new Response(null, { status: 404 });
  assert.equal((await fixture.request(`${path}/end`, { headers, method: 'POST' })).status, 200);
  await eventually(async () => (await fixture.records()).find(row => row.requestID === requestID)?.hangupCommandAccepted);
  await fixture.restart({ crash: true, mapRecords: rows => rows.map(row => ({ ...row, confirmationDeadline: Date.now() - 1 })) });
  const unresolved = await (await fixture.request(path, { headers })).json();
  assert.equal(unresolved.state, 'ended');
  assert.equal(unresolved.terminationConfirmed, false);
  assert.equal(unresolved.canRelease, undefined);
  await fixture.webhook(call, 'call.hangup');
  assert.equal((await (await fixture.request(path, { headers })).json()).terminationConfirmed, true);
  assert.deepEqual(fixture.hangups, [call.id]);
});

test('the immutable carrier bound releases an unconfirmed call without misrepresenting a receipt', async t => {
  const { fixture, path, headers, requestID } = await connected(t);
  const now = Date.now();
  await fixture.restart({ crash: true, mapRecords: rows => rows.map(row => ({ ...row,
    createdAt: now - 20_000, dialNotAfter: now - 15_000, expiresAt: now - 100, disconnectDeadline: null })) });
  const expired = await (await fixture.request(path, { headers })).json();
  assert.equal(expired.state, 'ended');
  assert.equal(expired.terminationConfirmed, false);
  assert.equal(expired.canRelease, true);
  assert.equal(expired.endReason, 'CARRIER_LIMIT');
  assert.deepEqual(fixture.hangups, []);
  const nextPhone = await fixture.phone();
  fixture.start(nextPhone);
  assert.notEqual((await eventually(() => fixture.calls[1])).body.command_id, requestID);
});
