import test from 'node:test';
import assert from 'node:assert/strict';
import { readFile, writeFile } from 'node:fs/promises';
import { join } from 'node:path';
import { randomUUID } from 'node:crypto';
import { fixture, eventually, socket } from './fixture.js';
import { createGateway } from '../src/gateway.js';

test('authenticated config contains caller ID, never provider secrets; unauthorized socket cannot dial', async t => {
  const f = await fixture(t);
  assert.equal((await fetch(`${f.origin}/v1/calls/config`)).status, 401);
  const res = await fetch(`${f.origin}/v1/calls/config`, { headers: f.auth });
  assert.deepEqual(await res.json(), { configured: true, fromNumber: '+48111222333' });
  await assert.rejects(socket(`${f.wsOrigin}/v1/calls/socket?token=${f.config.token}`));
  assert.equal(f.calls.length, 0);
});

test('unconfigured or damaged-storage service refuses dial and reports configured false', async t => {
  for (const mode of ['unconfigured', 'storage']) await t.test(mode, async t => {
    const f = await fixture(t);
    const config = { ...f.config, ...(mode === 'unconfigured' ? { configured: false } : { stateDirectory: join(f.config.stateDirectory, 'requests.json') }) };
    const gateway = createGateway({ config, telnyx: f.telnyx });
    await gateway.listen(0, '127.0.0.1'); t.after(() => gateway.close());
    const origin = `http://127.0.0.1:${gateway.server.address().port}`;
    assert.deepEqual(await (await fetch(`${origin}/v1/calls/config`, { headers: f.auth })).json(), { configured: false });
    await assert.rejects(socket(`${origin.replace('http:', 'ws:')}/v1/calls/socket`, f.auth));
    assert.equal(f.calls.length, 0);
  });
});

test('accepted phone sockets are bounded even before a call starts', async t => {
  const f = await fixture(t, { maxSockets: 2 });
  await f.phone(); await f.phone();
  await assert.rejects(f.phone());
  assert.equal(f.calls.length, 0);
});

test('real HTTP/WS bridge dials one inbound-only PSTN leg and transports the phone playback mix', async t => {
  const f = await fixture(t);
  const phone = await f.phone();
  const requestID = f.start(phone);
  await eventually(() => f.calls.length === 1);
  const call = f.calls[0];
  assert.equal(call.authorization, 'Bearer test-only-api-key');
  assert.equal(call.body.command_id, requestID);
  assert.equal(call.body.stream_track, 'inbound_track');
  assert.equal(call.body.stream_codec, 'PCMU');
  assert.equal(call.body.stream_bidirectional_mode, 'rtp');
  assert.equal(call.body.stream_bidirectional_codec, 'PCMU');
  assert.equal(call.body.stream_bidirectional_target_legs, 'self');
  assert.equal(call.body.stream_bidirectional_sampling_rate, 8000);
  assert.equal(call.body.time_limit_secs, 600);
  assert.equal(call.body.retry_on_timeout, false);
  assert.ok(!('record' in call.body) && !('transcription' in call.body));
  assert.ok(!JSON.stringify(call.body).includes(f.config.token));
  const media = await f.media(call);
  assert.equal((await f.webhook(call, 'call.answered')).status, 200);
  await eventually(() => phone.messages.some(m => m.state === 'connected'));
  media.send(JSON.stringify({ event: 'media', stream_id: 'stream-1', media: { track: 'outbound', chunk: '1', payload: Buffer.alloc(160, 128).toString('base64') } }));
  media.send(JSON.stringify({ event: 'media', stream_id: 'stream-1', media: { track: 'inbound', chunk: '1', payload: Buffer.alloc(160, 255).toString('base64') } }));
  const inbound = await eventually(() => phone.messages.find(m => m.type === 'audio'));
  assert.deepEqual(Buffer.from(inbound.payload, 'base64'), Buffer.alloc(960));
  phone.send(JSON.stringify({ type: 'audio', payload: Buffer.alloc(1920).toString('base64') }));
  await eventually(() => media.messages.filter(m => m.event === 'media').length === 2);
  assert.equal(Buffer.from(media.messages[0].media.payload, 'base64').length, 160);
  const speech = Buffer.alloc(960);
  for (let offset = 0; offset < speech.length; offset += 2) speech.writeInt16LE(16_384, offset);
  phone.send(JSON.stringify({ type: 'audio', payload: speech.toString('base64') }));
  await eventually(() => media.messages.filter(m => m.event === 'media').length === 3);
  assert.equal(phone.messages.filter(m => m.type === 'audio').length, 1, 'outbound echo must never reach translator');
  phone.send(JSON.stringify({ type: 'stop' }));
  await eventually(() => f.hangups.length === 1);
  assert.equal(f.hangups[0].id, call.id);
  const ended = await eventually(() => phone.messages.find(m => m.state === 'ended'));
  const { phoneInputFrames, phoneInputActiveFrames, carrierOutputFrames, carrierOutputActiveFrames, carrierInputFrames } = ended.mediaDiagnostics;
  assert.deepEqual({ phoneInputFrames, phoneInputActiveFrames, carrierOutputFrames, carrierOutputActiveFrames, carrierInputFrames },
    { phoneInputFrames: 2, phoneInputActiveFrames: 1, carrierOutputFrames: 3, carrierOutputActiveFrames: 1, carrierInputFrames: 1 });
  const stored = await readFile(join(f.config.stateDirectory, 'requests.json'), 'utf8');
  for (const secret of [f.config.apiKey, f.config.token, '+48111222444', 'payload', 'mediaDiagnostics']) assert.ok(!stored.includes(secret));
});

test('connected call duration is bounded and duplicate/out-of-order webhooks cannot revive it', async t => {
  const f = await fixture(t, { maxCallMs: 100 }); const phone = await f.phone(); f.start(phone);
  await eventually(() => f.calls.length === 1); const call = f.calls[0];
  await f.media(call); await f.webhook(call, 'call.answered');
  await eventually(() => phone.messages.some(m => m.state === 'connected'));
  await f.webhook(call, 'call.initiated');
  assert.equal(phone.messages.at(-1).state, 'connected');
  await eventually(() => f.hangups.length === 1);
  assert.ok(phone.messages.some(m => m.code === 'CALL_DURATION_LIMIT'));
  await f.webhook(call, 'call.answered');
  assert.equal(f.hangups.length, 1);
  assert.equal(phone.messages.filter(m => m.state === 'connected').length, 1);
});

test('signed answer and media may precede dial HTTP response without duplicate or regressing state', async t => {
  const f = await fixture(t); f.behavior.dialDelayMs = 150;
  const phone = await f.phone(); f.start(phone); await eventually(() => f.calls.length === 1);
  const call = f.calls[0]; await f.webhook(call, 'call.answered'); await f.media(call);
  await eventually(() => phone.messages.some(m => m.state === 'connected'));
  await new Promise(resolve => setTimeout(resolve, 160));
  assert.equal(phone.messages.at(-1).state, 'connected');
  assert.equal(f.calls.length, 1);
});

test('PCMU reorder window orders initial packets, suppresses duplicates and never mixes stream IDs', async t => {
  const f = await fixture(t); const phone = await f.phone(); f.start(phone);
  await eventually(() => f.calls.length === 1); const call = f.calls[0]; const media = await f.media(call);
  await f.webhook(call, 'call.answered'); await eventually(() => phone.messages.some(m => m.state === 'connected'));
  const packet = (chunk, value, streamID = 'stream-1') => media.send(JSON.stringify({ event: 'media', stream_id: streamID, media: { track: 'inbound', chunk: String(chunk), payload: Buffer.alloc(160, value).toString('base64') } }));
  packet(2, 128); packet(1, 255); packet(1, 255);
  await eventually(() => phone.messages.filter(m => m.type === 'audio').length === 2);
  assert.deepEqual(Buffer.from(phone.messages.find(m => m.type === 'audio').payload, 'base64'), Buffer.alloc(960));
  packet(3, 128, 'foreign-stream'); await eventually(() => f.hangups.length === 1);
  assert.equal(phone.messages.filter(m => m.type === 'audio').length, 2);
});

test('socket payload and pre-start idle lifetime are bounded', async t => {
  for (const mode of ['payload', 'idle']) await t.test(mode, async t => {
    const f = await fixture(t, { startMs: 70 }); const phone = await f.phone();
    if (mode === 'payload') phone.send('x'.repeat(20000));
    await eventually(() => phone.readyState === 3);
    assert.equal(f.calls.length, 0);
  });
});

test('new requests remain blocked while an uncertain provider call is unreconciled', async t => {
  const f = await fixture(t); f.behavior.loseDialResponse = true;
  const first = await f.phone(); f.start(first);
  await eventually(() => first.messages.some(m => m.code === 'DIAL_UNCERTAIN'));
  const second = await f.phone(); f.start(second);
  await eventually(() => second.messages.some(m => m.code === 'CALL_BUSY'));
  assert.equal(f.calls.length, 1);
});

test('stop fences media immediately but sends ended only after bounded carrier confirmation', async t => {
  const f = await fixture(t); f.behavior.hangupDelayMs = 150;
  const phone = await f.phone(); f.start(phone); await eventually(() => f.calls.length === 1);
  const call = f.calls[0]; const media = await f.media(call); await f.webhook(call, 'call.answered');
  await eventually(() => phone.messages.some(m => m.state === 'connected'));
  phone.send(JSON.stringify({ type: 'stop' }));
  await eventually(() => f.hangups.length === 1);
  assert.ok(!phone.messages.some(m => m.state === 'ended'), 'carrier acceptance is not yet known');
  assert.ok(media.messages.some(m => m.event === 'clear'), 'clear queued carrier media before awaiting hangup');
  const ended = await eventually(() => phone.messages.find(m => m.state === 'ended'));
  assert.equal(ended.terminationConfirmed, true);
});

test('failed carrier hangup reports unconfirmed closure, never a successful ended claim', async t => {
  const f = await fixture(t); f.behavior.hangupStatus = 503;
  const phone = await f.phone(); f.start(phone); await eventually(() => f.calls.length === 1);
  await eventually(() => phone.messages.some(m => m.state === 'ringing'));
  phone.send(JSON.stringify({ type: 'stop' }));
  const ended = await eventually(() => phone.messages.find(m => m.state === 'ended'));
  assert.equal(ended.terminationConfirmed, false);
  assert.ok(phone.messages.some(m => m.code === 'HANGUP_UNCONFIRMED'));
  assert.equal(f.hangups.length, 1);
});

test('malformed HTTP 2xx hangup acknowledgements never confirm termination', async t => {
  for (const body of [{ data: { result: 'rejected' } }, {}, null, { data: { result: true } }]) {
    await t.test(JSON.stringify(body), async t => {
      const f = await fixture(t); f.behavior.hangupBody = body;
      const phone = await f.phone(); f.start(phone); await eventually(() => f.calls.length === 1);
      await eventually(() => phone.messages.some(m => m.state === 'ringing'));
      phone.send(JSON.stringify({ type: 'stop' }));
      const ended = await eventually(() => phone.messages.find(m => m.state === 'ended'));
      assert.equal(ended.terminationConfirmed, false);
      assert.ok(phone.messages.some(m => m.code === 'HANGUP_UNCONFIRMED'));
      assert.equal(f.hangups.length, 1);
      const journal = JSON.parse(await readFile(join(f.config.stateDirectory, 'requests.json'), 'utf8'));
      assert.equal(journal[0].hangupAcknowledged, false);
    });
  }
});

test('remote hangup confirms termination without sending another hangup request', async t => {
  const f = await fixture(t); const phone = await f.phone(); f.start(phone); await eventually(() => f.calls.length === 1);
  await f.webhook(f.calls[0], 'call.hangup');
  const ended = await eventually(() => phone.messages.find(m => m.state === 'ended'));
  assert.equal(ended.terminationConfirmed, true);
  assert.equal(f.hangups.length, 0);
});

test('provider stop and socket close before a signed hangup end normally', async t => {
  for (const firstEvent of ['stop', 'close']) await t.test(firstEvent, async t => {
    const f = await fixture(t);
    const phone = await f.phone(); f.start(phone); await eventually(() => f.calls.length === 1);
    const call = f.calls[0]; const media = await f.media(call);
    assert.equal((await f.webhook(call, 'call.answered')).status, 200);
    await eventually(() => phone.messages.some(m => m.state === 'connected'));
    if (firstEvent === 'stop') media.send(JSON.stringify({ event: 'stop', stream_id: 'stream-1' }));
    else media.close(1000);
    await eventually(() => media.readyState === 3);
    assert.ok(!phone.messages.some(m => m.state === 'ended'), 'media close alone must not confirm a hangup');
    assert.equal((await f.webhook(call, 'streaming.stopped')).status, 200);
    assert.equal((await f.webhook(call, 'call.hangup')).status, 200);
    const ended = await eventually(() => phone.messages.find(m => m.state === 'ended'));
    assert.equal(ended.terminationConfirmed, true);
    assert.ok(!phone.messages.some(m => m.type === 'error'));
    assert.equal(f.hangups.length, 0);
  });
});

test('lost media without a signed hangup is reported and ends the call', async t => {
  const f = await fixture(t, { mediaCloseGraceMs: 60 });
  const phone = await f.phone(); f.start(phone); await eventually(() => f.calls.length === 1);
  const call = f.calls[0]; const media = await f.media(call);
  await f.webhook(call, 'call.answered');
  await eventually(() => phone.messages.some(m => m.state === 'connected'));
  media.close(1000);
  assert.equal((await f.webhook(call, 'call.hangup', {}, {})).status, 401);
  const ended = await eventually(() => phone.messages.find(m => m.state === 'ended'));
  assert.ok(phone.messages.some(m => m.code === 'MEDIA_DISCONNECTED'));
  assert.equal(ended.terminationConfirmed, true);
  assert.equal(f.hangups.length, 1);
});

test('cleanup deadline returns unconfirmed while late dial cleanup continues', async t => {
  const f = await fixture(t, { cleanupMs: 50 }); f.behavior.dialDelayMs = 150;
  const phone = await f.phone(); f.start(phone); await eventually(() => f.calls.length === 1);
  phone.send(JSON.stringify({ type: 'stop' }));
  const ended = await eventually(() => phone.messages.find(m => m.state === 'ended'));
  assert.equal(ended.terminationConfirmed, false);
  assert.equal(f.hangups.length, 0);
  await eventually(() => f.hangups.length === 1);
  assert.equal(f.calls.length, 1);
});

test('signed remote hangup can confirm closure while the hangup API is slow', async t => {
  const f = await fixture(t); f.behavior.hangupDelayMs = 300;
  const phone = await f.phone(); f.start(phone); await eventually(() => f.calls.length === 1);
  await eventually(() => phone.messages.some(m => m.state === 'ringing'));
  phone.send(JSON.stringify({ type: 'stop' })); await eventually(() => f.hangups.length === 1);
  await f.webhook(f.calls[0], 'call.hangup');
  const ended = await eventually(() => phone.messages.find(m => m.state === 'ended'));
  assert.equal(ended.terminationConfirmed, true);
});

test('provider client errors are not retried and do not keep the installation busy', async t => {
  const f = await fixture(t); f.behavior.dialStatus = 403;
  const first = await f.phone(); f.start(first);
  await eventually(() => first.messages.some(m => m.code === 'DIAL_REJECTED'));
  assert.equal(f.hangups.length, 0);
  f.behavior.dialStatus = 200;
  const second = await f.phone(); f.start(second); await eventually(() => f.calls.length === 2);
});

test('destination allowlist and single-call ownership reject unintended spend', async t => {
  const f = await fixture(t);
  const bad = await f.phone(); f.start(bad, randomUUID(), '+48123456789');
  await eventually(() => bad.messages.some(m => m.code === 'DESTINATION_NOT_ALLOWED'));
  assert.equal(f.calls.length, 0);
  const first = await f.phone(); f.start(first); await eventually(() => f.calls.length === 1);
  const second = await f.phone(); f.start(second);
  await eventually(() => second.messages.some(m => m.code === 'CALL_BUSY'));
  assert.equal(f.calls.length, 1);
});

test('duplicate requestID cannot redial, including after process restart', async t => {
  const f = await fixture(t);
  const first = await f.phone(); const id = f.start(first);
  await eventually(() => f.calls.length === 1);
  f.start(first, id.toUpperCase()); await eventually(() => first.messages.filter(m => m.type === 'state').length >= 2);
  assert.ok(!first.messages.some(m => m.type === 'error'));
  first.close(); await eventually(() => f.hangups.length === 1);
  await f.gateway.close();
  const next = createGateway({ config: f.config, telnyx: f.telnyx });
  await next.listen(0, '127.0.0.1'); t.after(() => next.close());
  const phone = await socket(`ws://127.0.0.1:${next.server.address().port}/v1/calls/socket`, f.auth); t.after(() => phone.terminate());
  f.start(phone, id.toUpperCase());
  await eventually(() => phone.messages.some(m => m.code === 'REQUEST_ALREADY_USED'));
  assert.equal(f.calls.length, 1);
});

test('unsigned/stale webhooks and signed but unrelated call IDs cannot connect or end an owned call', async t => {
  const f = await fixture(t); const phone = await f.phone(); f.start(phone);
  await eventually(() => f.calls.length === 1); const call = f.calls[0];
  assert.equal((await f.webhook(call, 'call.answered', {}, {})).status, 401);
  assert.equal((await f.webhook(call, 'call.answered', { call_control_id: 'v3:someone-else' })).status, 409);
  assert.equal((await f.webhook(call, 'call.hangup', { client_state: 'different' })).status, 409);
  assert.ok(!phone.messages.some(m => m.state === 'connected' || m.state === 'ended'));
  assert.equal(f.hangups.length, 0);
});

test('WS verifies exact issued URL and call ID before accepting media', async t => {
  const f = await fixture(t); const phone = await f.phone(); f.start(phone);
  await eventually(() => f.calls.length === 1); const call = f.calls[0];
  await assert.rejects(f.media(call, { signedURL: call.body.stream_url + '&tampered=1' }));
  const media = await f.media(call, { wrongID: true });
  await eventually(() => media.readyState === 3);
  await eventually(() => f.hangups.length === 1);
  assert.equal(f.hangups[0].id, call.id);
  assert.ok(!phone.messages.some(m => m.state === 'connected'));
});

test('phone disconnect during pending dial hangs up the late successful call exactly once', async t => {
  const f = await fixture(t); f.behavior.dialDelayMs = 100;
  const phone = await f.phone(); f.start(phone);
  await eventually(() => f.calls.length === 1); phone.close();
  await eventually(() => f.hangups.length === 1);
  assert.equal(f.hangups[0].id, f.calls[0].id);
});

test('uncertain dial is not retried; signed late event reconciles and hangs up', async t => {
  const f = await fixture(t); f.behavior.loseDialResponse = true;
  const phone = await f.phone(); const id = f.start(phone);
  await eventually(() => phone.messages.some(m => m.code === 'DIAL_UNCERTAIN'));
  assert.equal(f.calls.length, 1);
  await f.webhook(f.calls[0], 'call.initiated');
  await eventually(() => f.hangups.length === 1);
  const again = await f.phone(); f.start(again, id);
  await eventually(() => again.messages.some(m => m.code === 'REQUEST_ALREADY_USED'));
  assert.equal(f.calls.length, 1);
});

test('setup timeout, answered without media, media disconnect and shutdown all terminate PSTN', async t => {
  for (const mode of ['setup', 'answered-no-media', 'disconnect', 'shutdown']) {
    await t.test(mode, async t => {
      const expectSetupTimeout = mode === 'setup' || mode === 'answered-no-media';
      // The real filesystem sync and loopback HTTP must finish before the
      // setup deadline. Give slow runners time to reach the scenario under test.
      const f = await fixture(t, expectSetupTimeout ? { setupMs: 2000 } : {});
      const phone = await f.phone(); f.start(phone);
      await eventually(() => phone.messages.some(message => message.state === 'ringing'));
      assert.equal(f.calls.length, 1);
      const [call] = f.calls;
      if (mode === 'answered-no-media' || mode === 'disconnect') {
        assert.equal((await f.webhook(call, 'call.answered')).status, 200);
      }
      if (expectSetupTimeout) {
        await eventually(() => phone.messages.some(message => message.code === 'CALL_SETUP_TIMEOUT'), 5000);
        assert.ok(!phone.messages.some(message => message.state === 'connected'));
      }
      if (mode === 'disconnect') {
        const media = await f.media(call);
        await eventually(() => phone.messages.some(message => message.state === 'connected'));
        media.close();
        await eventually(() => phone.messages.some(message => message.code === 'MEDIA_DISCONNECTED'));
      }
      if (mode === 'shutdown') await f.gateway.close();
      await eventually(() => f.hangups.length === 1);
      assert.equal(f.hangups[0].id, call.id);
    });
  }
});

test('malformed phone audio and bounded translation queue fail closed', async t => {
  for (const mode of ['malformed', 'queue']) await t.test(mode, async t => {
    const f = await fixture(t, { audioQueueBytes: 320 }); const phone = await f.phone(); f.start(phone);
    await eventually(() => f.calls.length === 1); const call = f.calls[0];
    await f.media(call); await f.webhook(call, 'call.answered');
    await eventually(() => phone.messages.some(m => m.state === 'connected'));
    phone.send(JSON.stringify({ type: 'audio', payload: mode === 'malformed' ? '???' : Buffer.alloc(9600).toString('base64') }));
    await eventually(() => f.hangups.length === 1);
    assert.ok(phone.messages.some(m => m.code === (mode === 'malformed' ? 'INVALID_AUDIO' : 'AUDIO_BACKPRESSURE')));
  });
});

test('provider diagnostics retain only numeric HTTP status and bounded numeric codes, never details or credentials', async t => {
  const f = await fixture(t);
  const privateText = 'fixture-secret-phone-body-must-not-be-logged';
  f.behavior.dialStatus = 422;
  f.behavior.dialBody = { errors: [{ code: '10009', detail: privateText, title: privateText }, { code: privateText }, { code: '9'.repeat(100) }], secret: privateText };
  const phone = await f.phone(); f.start(phone);
  await eventually(() => phone.messages.some(m => m.code === 'DIAL_REJECTED'));
  const dial = f.logs.find(event => event.event === 'DIAL_REJECTED');
  assert.equal(dial?.httpStatus, 422);
  assert.deepEqual(dial?.providerCodes, ['10009']);
  f.behavior.dialStatus = 200; f.behavior.dialBody = null;
  const next = await f.phone(); f.start(next);
  await eventually(() => next.messages.some(m => m.state === 'ringing'));
  f.behavior.hangupStatus = 500;
  f.behavior.hangupBody = { errors: [{ code: '90001', detail: privateText }] };
  next.send(JSON.stringify({ type: 'stop' }));
  await eventually(() => next.messages.some(m => m.state === 'ended'));
  const hangup = f.logs.find(event => event.event === 'HANGUP_UNCONFIRMED');
  assert.equal(hangup?.httpStatus, 500);
  assert.deepEqual(hangup?.providerCodes, ['90001']);
  assert.equal(JSON.stringify(f.logs).includes(privateText), false);
  assert.equal(JSON.stringify(phone.messages).includes('10009'), false);
});

test('shutdown does not hang up expired restored historical legs', async t => {
  const f = await fixture(t); const phone = await f.phone(); f.start(phone);
  await eventually(() => phone.messages.some(m => m.state === 'ringing'));
  phone.send(JSON.stringify({ type: 'stop' }));
  await eventually(() => phone.messages.some(m => m.state === 'ended'));
  await f.gateway.close();
  const path = join(f.config.stateDirectory, 'requests.json');
  const rows = JSON.parse(await readFile(path, 'utf8'));
  Object.assign(rows[0], { createdAt: Date.now() - 4000000, dialNotAfter: Date.now() - 3900000, expiresAt: Date.now() - 1000, hangupAcknowledged: false, ended: true });
  await writeFile(path, JSON.stringify(rows));
  const before = f.hangups.length;
  const restarted = createGateway({ config: f.config, telnyx: f.telnyx });
  t.after(() => restarted.close());
  await restarted.listen(0, '127.0.0.1');
  await restarted.close();
  assert.equal(f.hangups.length, before);
  assert.equal(f.calls.length, 1);
});
