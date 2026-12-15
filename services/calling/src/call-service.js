import { Buffer } from 'node:buffer';
import { createHash, randomBytes, randomUUID, timingSafeEqual } from 'node:crypto';
import { E164, UUID } from './config.js';
import { allowsDestination } from './destinations.js';
import { phoneAccess, verifyTelnyx } from './security.js';
import { decodeAudio, decodeMuLaw, PhoneToPSTN, PSTNToPhone } from './audio.js';
import { createTelnyxClient, providerDiagnostics } from './telnyx.js';
import { createTelnyxOAuth } from './telnyx-oauth.js';
import { createTelnyxConnections } from './telnyx-connections.js';
import { providerLimits, reservationLifetime, RECOVERY_TOKEN_HASH } from './request-records.js';

const INBOUND_REORDER_PACKETS = 10;
const INBOUND_REORDER_MS = 40;
const AUDIO_ACTIVITY_PCM16 = 200;
const CARRIER_MAX_CALL_MS = 14_400_000;
const PHONE_RECOVERY_MS = 60_000;
const PHONE_LEASE_MS = 25_000;
const MEDIA_RECOVERY_MS = 30_000;
const SESSION_PATH = /^\/v1\/calls\/sessions\/([0-9a-f-]{36})(?:\/(socket|end))?$/i;
const RECOVERY_BEARER = /^Bearer (fpc_[A-Za-z0-9_-]{43})$/;

function hasPCMActivity(pcm) {
  for (let i = 0; i < pcm.length; i += 2) {
    if (Math.abs(pcm.readInt16LE(i)) >= AUDIO_ACTIVITY_PCM16) return true;
  }
  return false;
}

// Shared policy. Socket and journal adapters own only runtime I/O.
export function createCallService({ config, journalFactory, connectionsStore, waitUntil = () => {}, telnyx = createTelnyxClient({ apiKey: config.apiKey, timeoutMs: config.limits.providerTimeoutMs }), log = () => {} }) {
  const limits = config.limits;
  const phoneRecoveryMs = limits.phoneRecoveryMs ?? PHONE_RECOVERY_MS;
  const connections = createTelnyxConnections(config, connectionsStore, scheduleMaintenance);
  const telnyxOAuth = createTelnyxOAuth(config, connections);
  const callingAccess = headers => connections.access(headers) ?? phoneAccess(headers, config);
  const sessions = new Map();
  const clients = new Set();
  const pending = new Set();
  let shuttingDown = false, healthy = true, journal = null, closePromise, recoveryPromise;
  if (config.configured) {
    try {
      journal = journalFactory();
      for (const record of journal.records.values()) {
        const resumed = record.recoveryTokenHash && record.answered && !record.ended;
        const session = { ...record, restored: true, ended: !resumed, state: resumed ? 'preparing' : 'ended' };
        if (resumed) {
          resetMediaBuffers(session);
          session.disconnectDeadline ??= Date.now() + phoneRecoveryMs;
          journal.save(session);
          armDisconnect(session);
        } else if (record.recoveryTokenHash && !record.ended) {
          session.endReason = 'SETUP_FAILED';
          session.failureCode = 'CALL_SETUP_TIMEOUT';
          session.confirmationDeadline = Date.now() + limits.cleanupMs;
          journal.save(session);
        }
        sessions.set(record.requestID, session);
      }
    } catch { healthy = false; log({ event: 'STORAGE_UNAVAILABLE' }); }
  }
  const ready = () => config.configured && healthy && !shuttingDown && ![...sessions.values()].some(s => s.restored && !s.hangupAcknowledged && s.expiresAt > Date.now());
  const track = promise => { pending.add(promise); promise.then(() => pending.delete(promise), () => pending.delete(promise)); waitUntil(promise); return promise; };
  function scheduleMaintenance() {
    if (!journal?.arm || !healthy) return;
    const now = Date.now(), deadlines = [];
    for (const session of sessions.values()) if (!session.hangupAcknowledged && session.expiresAt > now) {
      deadlines.push(session.expiresAt);
      if (!session.ended && session.disconnectDeadline) deadlines.push(Math.max(now + 1, session.disconnectDeadline));
      if (session.ended && session.callID && !session.awaitingRemoteEnd) deadlines.push(Math.max(now + 1, session.recoveryAfter || now));
    }
    const connectionExpiry = connections.nextExpiry();
    if (connectionExpiry) deadlines.push(Math.max(now + 1, connectionExpiry * 1000));
    track(journal.arm(deadlines.length ? Math.min(...deadlines) : null).catch(() => { healthy = false; log({ event: 'STORAGE_UNAVAILABLE' }); }));
  }
  function persist(session) {
    if (!healthy) return false;
    try { journal.save(session); scheduleMaintenance(); return true; }
    catch { healthy = false; log({ event: 'STORAGE_UNAVAILABLE' }); return false; }
  }
  function send(ws, message) {
    if (!ws || ws.readyState !== 1) return false;
    if (typeof ws.bufferedAmount === 'number' && ws.bufferedAmount > limits.maxBufferedBytes) { ws.terminate(); return false; }
    try { ws.send(JSON.stringify(message)); return true; }
    catch { ws.terminate(); return false; }
  }
  function stateEnvelope(session, value = session.state, terminationConfirmed) {
    if (session.recoveryTokenHash) {
      const ending = session.ended && !session.hangupAcknowledged && Date.now() < (session.confirmationDeadline ?? 0);
      const state = session.ended ? (ending ? 'preparing' : 'ended') : value;
      return { type: 'state', state, recoverable: true, answered: Boolean(session.answered),
        mediaAvailable: Boolean(session.streamID) && Boolean(session.answered) && !session.ended, ending,
        ...(session.endReason ? { endReason: session.endReason } : {}),
        ...(session.failureCode ? { failureCode: session.failureCode } : {}),
        ...(state === 'ended' ? { terminationConfirmed: session.hangupAcknowledged, releaseAfterMs: session.expiresAt,
          ...(!session.hangupAcknowledged && Date.now() >= session.expiresAt ? { canRelease: true } : {}) } : {}),
        ...(state === 'ended' && session.mediaDiagnostics ? { mediaDiagnostics: session.mediaDiagnostics } : {}) };
    }
    return { type: 'state', state: value, ...(session.callID ? { callID: session.callID } : {}),
      ...(typeof terminationConfirmed === 'boolean' ? { terminationConfirmed } : {}),
      ...(value === 'ended' && session.mediaDiagnostics ? { mediaDiagnostics: session.mediaDiagnostics } : {}) };
  }
  function state(session, value, terminationConfirmed) {
    if (session.ended && value !== 'ended') return;
    session.state = value;
    send(session.phone, stateEnvelope(session, value, terminationConfirmed));
  }
  function closeSocket(ws, code = 1000) {
    if (!ws || ws.readyState >= 2) return;
    ws.close(code);
    const timer = setTimeout(() => ws.terminate(), 250); timer.unref?.();
  }
  function hangup(session) {
    if (session.recoveryTokenHash) return advanceClosure(session);
    if (session.hangupAcknowledged) return Promise.resolve(true);
    if (session.hangupTask) return session.hangupTask;
    if (!session.callID) return Promise.resolve(false);
    session.recoveryAfter = Date.now() + limits.recoveryRetryMs;
    persist(session);
    session.hangupTask = track((async () => {
      try {
        // Same deterministic command ID on recovery; never reuse the dial ID.
        await telnyx.hangup(session.callID, `hangup-${session.requestID}`);
        session.hangupAcknowledged = true;
        persist(session);
      } catch (error) { log({ event: 'HANGUP_UNCONFIRMED', requestID: session.requestID, ...providerDiagnostics(error) }); }
      finally { session.hangupTask = null; }
      return session.hangupAcknowledged;
    })());
    return session.hangupTask;
  }
  function publishClosure(session) {
    const snapshot = stateEnvelope(session);
    send(session.phone, snapshot);
    if (snapshot.state === 'ended') closeSocket(session.phone);
  }
  function confirmClosure(session) {
    if (session.hangupAcknowledged) return;
    session.hangupAcknowledged = true;
    clearTimeout(session.confirmationTimer);
    persist(session);
    log({ event: 'CALL_END_CONFIRMED', requestID: session.requestID, reason: session.endReason ?? 'PROVIDER_ENDED' });
    publishClosure(session);
  }
  function advanceClosure(session) {
    if (session.hangupAcknowledged || !session.callID || Date.now() >= session.expiresAt) return Promise.resolve(session.hangupAcknowledged);
    if (session.hangupTask) return session.hangupTask;
    session.recoveryAfter = Date.now() + limits.recoveryRetryMs;
    persist(session);
    session.hangupTask = track(Promise.resolve().then(async () => {
      try {
        if (session.hangupAcknowledged) return true;
        if (!session.hangupCommandAccepted) {
          // The provider deduplicates retries of the same closing intent.
          await telnyx.hangup(session.callID, `hangup-${session.requestID}`);
          session.hangupCommandAccepted = true;
          persist(session);
        }
      } catch (error) {
        log({ event: 'HANGUP_UNCONFIRMED', requestID: session.requestID, ...providerDiagnostics(error) });
      }
      try {
        if (!session.hangupAcknowledged && await telnyx.isEnded?.(session.callID)) confirmClosure(session);
      } catch (error) {
        log({ event: 'HANGUP_STATUS_UNAVAILABLE', requestID: session.requestID, ...providerDiagnostics(error) });
      }
      return session.hangupAcknowledged;
    }).finally(() => { session.hangupTask = null; }));
    return session.hangupTask;
  }
  function stopMedia(session, code = 1000) {
    clearTimeout(session.streamTimer); clearTimeout(session.reorderTimer); clearInterval(session.outputTimer);
    session.streamTimer = session.reorderTimer = session.outputTimer = null;
    const media = session.media;
    session.media = session.streamID = null;
    resetMediaBuffers(session);
    send(media, { event: 'clear' }); closeSocket(media, code);
  }
  function resetMediaBuffers(session) {
    session.audioQueue = Buffer.alloc(0);
    session.reorder = new Map();
    session.reorderStartedAt = undefined;
    session.lastChunk = -1;
    session.downsample = new PhoneToPSTN();
    session.upsample = new PSTNToPhone();
  }
  function finishRecoverable(session, error, { remoteEnded, endReason, limitExpired }) {
    if (session.ended) {
      if (remoteEnded) confirmClosure(session);
      else if (session.callID && session.recoveryAfter <= Date.now()) void advanceClosure(session);
      return;
    }
    session.ended = true;
    session.endReason = endReason ?? (remoteEnded ? 'REMOTE_END' : error ? 'SETUP_FAILED' : 'LOCAL_END');
    session.failureCode = error;
    session.confirmationDeadline = Date.now() + limits.cleanupMs;
    if (remoteEnded) session.hangupAcknowledged = true;
    if (limitExpired) session.confirmationDeadline = Date.now();
    clearTimeout(session.setupTimer); clearTimeout(session.disconnectTimer); clearTimeout(session.phoneLeaseTimer);
    clearTimeout(session.mediaRestartTimer);
    session.disconnectDeadline = null;
    stopMedia(session);
    persist(session);
    log({ event: session.hangupAcknowledged ? 'CALL_END_CONFIRMED' : 'CALL_END_REQUESTED', requestID: session.requestID, reason: session.endReason,
      ...(session.failureCode ? { failureCode: session.failureCode } : {}) });
    publishClosure(session);
    if (!session.hangupAcknowledged && !limitExpired) {
      session.confirmationTimer = setTimeout(() => publishClosure(session), limits.cleanupMs);
      session.confirmationTimer.unref?.();
      if (!session.dialPending) void advanceClosure(session);
    }
  }
  function finish(session, error, options = {}) {
    if (session.recoveryTokenHash) return finishRecoverable(session, error, options);
    const { remoteEnded = false, awaitRemoteEnd = false, diagnostic } = options;
    if (remoteEnded) { session.hangupAcknowledged = true; session.confirmRemoteEnd?.(true); }
    if (!session.ended) {
      session.ended = true;
      const grace = awaitRemoteEnd ? Math.max(0, Math.min(limits.mediaCloseGraceMs, limits.cleanupMs - 1)) : 0;
      session.awaitingRemoteEnd = grace > 0;
      if (session.awaitingRemoteEnd) session.recoveryAfter = Math.max(session.recoveryAfter || 0, Date.now() + grace);
      clearTimeout(session.setupTimer); clearTimeout(session.durationTimer); clearTimeout(session.streamTimer);
      clearTimeout(session.reorderTimer); clearInterval(session.outputTimer);
      session.audioQueue = Buffer.alloc(0); session.reorder?.clear();
      if (error && !session.awaitingRemoteEnd) send(session.phone, { type: 'error', code: error, ...(diagnostic ? { diagnostic } : {}) });
      persist(session);
      // Fence both media directions before any provider wait. Ask Telnyx to
      // discard already-queued playback, then close its media socket.
      send(session.media, { event: 'clear' }); closeSocket(session.media);
      const remoteConfirmation = new Promise(resolve => { session.confirmRemoteEnd = resolve; });
      let deadline;
      const cleanup = (async () => {
        if (session.awaitingRemoteEnd) {
          // Telnyx's media stop and signed call.hangup travel independently.
          // Silence both legs immediately, but classify the close after this window.
          let graceTimer;
          const endedRemotely = await Promise.race([
            remoteConfirmation, new Promise(resolve => { graceTimer = setTimeout(() => resolve(false), grace); })
          ]);
          clearTimeout(graceTimer);
          session.awaitingRemoteEnd = false;
          if (endedRemotely || session.hangupAcknowledged) return true;
          send(session.phone, { type: 'error', code: error });
        }
        if (session.dialPending) await session.dialPromise;
        return session.hangupAcknowledged || await hangup(session);
      })();
      session.endingPromise = track((async () => {
        const confirmed = session.hangupAcknowledged || await Promise.race([
          cleanup, remoteConfirmation,
          new Promise(resolve => { deadline = setTimeout(() => resolve(false), limits.cleanupMs); })
        ]);
        clearTimeout(deadline);
        session.confirmRemoteEnd = null;
        if (!confirmed) send(session.phone, { type: 'error', code: 'HANGUP_UNCONFIRMED' });
        state(session, 'ended', Boolean(confirmed));
        closeSocket(session.phone);
      })());
    } else if (remoteEnded) persist(session);
    // Recovered sessions have no live terminal handshake. A signed late event
    // can still reconcile a previously unknown provider call and clean it up.
    if (!session.endingPromise && !remoteEnded) hangup(session);
  }
  function failSocket(ws, code) { send(ws, { type: 'error', code }); send(ws, { type: 'state', state: 'ended', terminationConfirmed: true }); closeSocket(ws); }
  function bindCallID(session, id) {
    if (typeof id !== 'string' || id.length === 0 || id.length > 512) return false;
    if (session.callID && session.callID !== id) return false;
    if (session.recoveryTokenHash && session.callID === id) return true;
    if ([...sessions.values()].some(other => other !== session && other.callID === id)) return false;
    session.callID = id;
    if (!persist(session)) { finish(session, 'STORAGE_UNAVAILABLE'); return false; }
    return true;
  }
  function maybeConnected(session) {
    if (session.ended || session.outputTimer || !session.answered || !session.streamID) return;
    clearTimeout(session.setupTimer);
    state(session, 'connected');
    if (session.recoveryTokenHash) log({ event: 'CALL_MEDIA_READY', requestID: session.requestID, elapsedMs: Date.now() - session.createdAt });
    if (!session.recoveryTokenHash) session.durationTimer = setTimeout(() => finish(session, 'CALL_DURATION_LIMIT'), limits.maxCallMs);
    session.outputTimer = setInterval(() => {
      if (session.ended || !session.audioQueue.length) return;
      if (session.audioQueue.length < 160 && Date.now() - session.lastAudioAt < 40) return;
      // Pace raw PCMU to realtime, pad only the final sub-frame with silence.
      const count = Math.min(160, session.audioQueue.length);
      const frame = Buffer.alloc(160, 255);
      session.audioQueue.copy(frame, 0, 0, count);
      session.audioQueue = session.audioQueue.subarray(count);
      if (!send(session.media, { event: 'media', media: { payload: frame.toString('base64') } })) {
        lostMedia(session, session.media, 'MEDIA_DISCONNECTED');
        return;
      }
      session.mediaDiagnostics.carrierOutputFrames += 1;
      if (frame.some(byte => Math.abs(decodeMuLaw(byte)) >= AUDIO_ACTIVITY_PCM16)) session.mediaDiagnostics.carrierOutputActiveFrames += 1;
    }, 20);
  }
  function configuredMedia(session) {
    return { stream_url: session.streamURL, stream_track: 'inbound_track', stream_codec: 'PCMU',
      stream_bidirectional_mode: 'rtp', stream_bidirectional_codec: 'PCMU', stream_bidirectional_sampling_rate: 8000,
      stream_bidirectional_target_legs: 'self' };
  }
  function restartMedia(session) {
    if (session.ended || session.streamID || session.media || session.mediaRestarted || !session.callID || !telnyx.startMedia) return;
    clearTimeout(session.mediaRestartTimer);
    session.mediaRestarted = true;
    track(telnyx.startMedia(session.callID, { ...configuredMedia(session), enable_reconnect: true,
      client_state: session.clientState, command_id: randomUUID() }).catch(error => {
      log({ event: 'STREAM_RESTART_FAILED', requestID: session.requestID, ...providerDiagnostics(error) });
    }));
  }
  function armMediaRecovery(session, delay = MEDIA_RECOVERY_MS) {
    clearTimeout(session.mediaRestartTimer);
    session.mediaRestartTimer = setTimeout(() => {
      session.mediaRestartTimer = null;
      restartMedia(session);
    }, delay);
    session.mediaRestartTimer.unref?.();
  }
  function lostMedia(session, ws, reason, options) {
    if (session.ended || session.media !== ws) return;
    if (!session.recoveryTokenHash || !session.answered) return finish(session, reason, options);
    stopMedia(session, 1012);
    send(session.phone, stateEnvelope(session));
    log({ event: 'CALL_MEDIA_LOST', requestID: session.requestID, reason });
    armMediaRecovery(session);
  }
  async function dial(session, to) {
    session.dialPending = true;
    try {
      // Storage completion is a hard barrier before the irreversible dial.
      try { await journal.sync?.(); }
      catch {
        healthy = false;
        // No provider request has started, so closure is known even though
        // the local reservation could not be committed.
        session.hangupAcknowledged = true;
        log({ event: 'STORAGE_UNAVAILABLE' });
        finish(session, 'STORAGE_UNAVAILABLE');
        return;
      }
      if (session.ended || shuttingDown || Date.now() >= session.dialNotAfter) {
        session.hangupAcknowledged = true; persist(session);
        if (!session.ended) finish(session, 'CALL_SETUP_TIMEOUT');
        return;
      }
      const callID = await telnyx.dial({ connection_id: config.connectionID, from: config.fromNumber, to,
        command_id: session.requestID, client_state: session.clientState,
        webhook_url: `${config.publicURL}/v1/telnyx/webhooks`, webhook_url_method: 'POST',
        ...configuredMedia(session), send_silence_when_idle: true,
        ...providerLimits(session.recoveryTokenHash ? { ...limits, maxCallMs: CARRIER_MAX_CALL_MS } : limits),
        ...(session.recoveryTokenHash ? { enable_reconnect: true } : {}), retry_on_timeout: false });
      if (!bindCallID(session, callID)) { finish(session, 'CALL_CORRELATION_FAILED'); return; }
      if (session.ended || (shuttingDown && !session.answered)) await hangup(session);
      else if (session.state !== 'connected' && !(session.recoveryTokenHash && session.answered)) state(session, 'ringing');
    } catch (error) {
      const code = error.code === 'DIAL_REJECTED' ? 'DIAL_REJECTED' : 'DIAL_UNCERTAIN';
      log({ event: code, requestID: session.requestID, ...providerDiagnostics(error) });
      if (session.recoveryTokenHash && session.answered && session.callID && !session.ended) return;
      if (code === 'DIAL_REJECTED' && !session.callID) session.hangupAcknowledged = true;
      finish(session, code);
    } finally { session.dialPending = false; }
  }
  function start(ws, message, access) {
    if (!ready()) return failSocket(ws, 'NOT_CONFIGURED');
    if (typeof message.requestID === 'string') message.requestID = message.requestID.toLowerCase();
    if (!UUID.test(message.requestID) || typeof message.to !== 'string' || !E164.test(message.to) || typeof message.sourceLanguage !== 'string' || typeof message.targetLanguage !== 'string' || !/^[a-z]{2,3}(?:-[A-Za-z]{2,8})?$/.test(message.sourceLanguage) || !/^[a-z]{2,3}(?:-[A-Za-z]{2,8})?$/.test(message.targetLanguage) || message.sourceLanguage === message.targetLanguage) return failSocket(ws, 'INVALID_START');
    const proofHash = message.recoveryTokenHash;
    if (proofHash !== undefined && (typeof proofHash !== 'string' || !RECOVERY_TOKEN_HASH.test(proofHash))) {
      if (ws.session) return phoneLost(ws.session, ws, 'INVALID_START');
      return failSocket(ws, 'INVALID_START');
    }
    const fingerprint = JSON.stringify([message.to, message.sourceLanguage, message.targetLanguage, proofHash]);
    if (ws.session) {
      if (ws.session.requestID === message.requestID && ws.session.fingerprint === fingerprint && !ws.session.ended) state(ws.session, ws.session.state);
      else if (ws.session.recoveryTokenHash && ws.session.answered) phoneLost(ws.session, ws, 'INVALID_STATE');
      else finish(ws.session, 'INVALID_STATE');
      return;
    }
    if (access?.connectionID) {
      try {
        if (!connections.accessByID(access.connectionID)) return failSocket(ws, 'UNAUTHORIZED');
      } catch { return failSocket(ws, 'STORAGE_UNAVAILABLE'); }
    } else if (access && access.expiresAt * 1000 <= Date.now()) return failSocket(ws, 'UNAUTHORIZED');
    if (sessions.has(message.requestID)) return failSocket(ws, 'REQUEST_ALREADY_USED');
    if (!allowsDestination(config, message.to)) return failSocket(ws, 'DESTINATION_NOT_ALLOWED');
    if ([...sessions.values()].some(s => !s.ended || s.dialPending || (!s.hangupAcknowledged && Date.now() < s.expiresAt))) return failSocket(ws, 'CALL_BUSY');
    const nonce = randomBytes(32).toString('hex');
    const createdAt = Date.now();
    const lifetime = reservationLifetime(createdAt, proofHash ? { ...limits, maxCallMs: CARRIER_MAX_CALL_MS } : limits);
    const session = { requestID: message.requestID, createdAt, ...lifetime, recoveryAfter: 0, recoveryTokenHash: proofHash,
      clientState: randomBytes(32).toString('base64'), callID: null, ended: false, hangupAcknowledged: false,
      streamURL: `${config.publicURL.replace('https:', 'wss:')}/v1/telnyx/media?session=${message.requestID}&nonce=${nonce}`,
      phone: ws, state: 'preparing', fingerprint };
    resetMediaBuffers(session);
    if (!persist(session)) return failSocket(ws, 'STORAGE_UNAVAILABLE');
    sessions.set(session.requestID, session); ws.session = session; clearTimeout(ws.startTimer);
    scheduleMaintenance();
    state(session, 'preparing');
    renewPhoneLease(session, ws);
    session.setupTimer = setTimeout(() => finish(session, 'CALL_SETUP_TIMEOUT'), limits.setupMs);
    session.dialPromise = track(dial(session, message.to));
  }
  function armDisconnect(session) {
    clearTimeout(session.disconnectTimer);
    if (session.ended || !session.disconnectDeadline) return;
    const wait = Math.max(0, Math.min(session.disconnectDeadline, session.expiresAt) - Date.now());
    session.disconnectTimer = setTimeout(() => checkRecoveryDeadline(session), wait);
    session.disconnectTimer.unref?.();
  }
  function checkRecoveryDeadline(session) {
    if (!session.recoveryTokenHash || session.ended) return;
    const now = Date.now();
    if (now >= session.expiresAt) finish(session, 'CALL_DURATION_LIMIT', { endReason: 'CARRIER_LIMIT', limitExpired: true });
    else if (!session.phone && session.disconnectDeadline && now >= session.disconnectDeadline) {
      finish(session, 'PHONE_DISCONNECTED', { endReason: 'PHONE_DISCONNECTED' });
    }
  }
  function renewPhoneLease(session, ws) {
    if (!session.recoveryTokenHash || session.ended || session.phone !== ws) return;
    clearTimeout(session.phoneLeaseTimer);
    session.phoneLeaseTimer = setTimeout(() => phoneLost(session, ws, 'PHONE_DISCONNECTED'), PHONE_LEASE_MS);
    session.phoneLeaseTimer.unref?.();
  }
  function phoneLost(session, ws, reason) {
    if (session.ended || session.phone !== ws) return;
    if (!session.recoveryTokenHash || !session.answered) {
      finish(session, reason);
      return;
    }
    clearTimeout(session.phoneLeaseTimer);
    session.phone = null;
    clearTimeout(session.reorderTimer);
    session.reorderTimer = null;
    const lastChunk = session.lastChunk;
    resetMediaBuffers(session);
    session.lastChunk = lastChunk;
    send(session.media, { event: 'clear' });
    session.disconnectDeadline ??= Date.now() + phoneRecoveryMs;
    persist(session);
    armDisconnect(session);
    closeSocket(ws, 1012);
    log({ event: 'CALL_PHONE_LOST', requestID: session.requestID, reason });
  }
  function rateAllowed(ws) {
    const now = Date.now();
    if (!ws.rateStart || now - ws.rateStart >= 1000) { ws.rateStart = now; ws.rateCount = 0; }
    return ++ws.rateCount <= limits.maxMessagesPerSecond;
  }
  function attachPhone(ws, session) {
    checkRecoveryDeadline(session);
    if (session.ended) {
      send(ws, stateEnvelope(session));
      closeSocket(ws);
      return false;
    }
    const oldPhone = session.phone;
    const detachedSince = session.disconnectDeadline ? session.disconnectDeadline - phoneRecoveryMs : null;
    session.phone = ws;
    ws.session = session;
    ws.resumed = true;
    clearTimeout(session.disconnectTimer); clearTimeout(session.phoneLeaseTimer);
    session.disconnectDeadline = null;
    session.restored = false;
    if (!persist(session)) {
      phoneLost(session, ws, 'STORAGE_UNAVAILABLE');
      closeSocket(oldPhone, 1012);
      return false;
    }
    closeSocket(oldPhone, 1012);
    renewPhoneLease(session, ws);
    send(ws, stateEnvelope(session));
    if (detachedSince !== null) log({ event: 'CALL_PHONE_RESUMED', requestID: session.requestID, elapsedMs: Math.max(0, Date.now() - detachedSince) });
    if (session.answered && !session.media && !session.mediaRestartTimer) armMediaRecovery(session);
    return true;
  }
  function phoneConnection(ws, access, resume) {
    if (resume) {
      if (!attachPhone(ws, resume)) return;
    } else ws.startTimer = setTimeout(() => failSocket(ws, 'START_TIMEOUT'), limits.startMs);
    const phoneFailure = code => ws.session ? phoneLost(ws.session, ws, code) : failSocket(ws, code);
    ws.on('message', (raw, binary) => {
      if (ws.session && ws.session.phone !== ws) return;
      if (!rateAllowed(ws)) return phoneFailure('RATE_LIMIT');
      try {
        if (binary || Buffer.byteLength(raw) > limits.maxFrameBytes) throw new Error('INVALID_MESSAGE');
        const message = JSON.parse(raw);
        if (!message || typeof message !== 'object') throw new Error('INVALID_MESSAGE');
        if (message.type === 'start' && !ws.resumed) return start(ws, message, access);
        if (message.type === 'stop') return ws.session ? finish(ws.session) : failSocket(ws, 'INVALID_STATE');
        if (message.type === 'heartbeat' && ws.session?.recoveryTokenHash) return renewPhoneLease(ws.session, ws);
        if (message.type !== 'audio') throw new Error('INVALID_MESSAGE');
        const session = ws.session;
        if (session?.ended) return;
        if (session?.recoveryTokenHash && session.answered && !session.streamID) return;
        if (!session || session.state !== 'connected') throw new Error('AUDIO_NOT_READY');
        const pcm = decodeAudio(message.payload, limits.maxPCMBytes, true);
        renewPhoneLease(session, ws);
        session.mediaDiagnostics.phoneInputFrames += 1;
        if (hasPCMActivity(pcm)) session.mediaDiagnostics.phoneInputActiveFrames += 1;
        const bytes = session.downsample.push(pcm);
        if (session.audioQueue.length + bytes.length > limits.audioQueueBytes) throw new Error('AUDIO_BACKPRESSURE');
        session.audioQueue = Buffer.concat([session.audioQueue, bytes]);
        session.lastAudioAt = Date.now();
      } catch (error) {
        const code = ['INVALID_AUDIO', 'AUDIO_BACKPRESSURE', 'AUDIO_NOT_READY', 'INVALID_MESSAGE'].includes(error.message) ? error.message : 'INVALID_MESSAGE';
        if (code === 'AUDIO_BACKPRESSURE' && ws.session?.recoveryTokenHash && ws.session.answered) {
          ws.session.audioQueue = Buffer.alloc(0);
          return;
        }
        phoneFailure(code);
      }
    });
    ws.on('close', () => { clearTimeout(ws.startTimer); if (ws.session) phoneLost(ws.session, ws, 'PHONE_DISCONNECTED'); });
  }
  function reorderDelay(session) {
    return session.reorderStartedAt === undefined ? 0 : Math.min(60_000, Math.max(0, Date.now() - session.reorderStartedAt));
  }
  function forwardInbound(session, chunk, data) {
    if (chunk <= session.lastChunk) return;
    session.lastChunk = chunk;
    if (session.state === 'connected' && session.phone) {
      if (send(session.phone, { type: 'audio', payload: session.upsample.push(data).toString('base64') })) {
        session.mediaDiagnostics.carrierInputFrames += 1;
      } else {
        phoneLost(session, session.phone, 'PHONE_DISCONNECTED');
      }
    }
  }
  function flushInbound(session) {
    session.reorderTimer = null;
    if (session.ended) return;
    const stats = session.mediaDiagnostics;
    stats.maxReorderDelayMs = Math.max(stats.maxReorderDelayMs, reorderDelay(session));
    session.reorderStartedAt = undefined;
    for (const chunk of [...session.reorder.keys()].sort((a, b) => a - b)) {
      const data = session.reorder.get(chunk); session.reorder.delete(chunk);
      forwardInbound(session, chunk, data);
      if (session.ended) return;
    }
  }
  function mediaConnection(ws, session) {
    session.media = ws;
    const stats = session.mediaDiagnostics ??= {
      reorderHighWater: 0, earlyFlushes: 0, maxReorderDelayMs: 0,
      phoneInputFrames: 0, phoneInputActiveFrames: 0, carrierOutputFrames: 0, carrierOutputActiveFrames: 0, carrierInputFrames: 0
    };
    session.streamTimer = setTimeout(() => lostMedia(session, ws, 'STREAM_START_TIMEOUT'), limits.streamStartMs);
    ws.on('message', (raw, binary) => {
      if (session.ended || session.media !== ws) return;
      const frameBytes = Buffer.byteLength(raw);
      const reject = reason => {
        const diagnostic = { reason, frameBytes, messagesInWindow: ws.rateCount ?? 0,
          reorderDepth: session.reorder.size, reorderDelayMs: reorderDelay(session) };
        lostMedia(session, ws, 'INVALID_PROVIDER_MEDIA', { diagnostic });
      };
      if (binary) return reject('BINARY_FRAME');
      if (frameBytes > limits.maxFrameBytes) return reject('FRAME_TOO_LARGE');
      if (!rateAllowed(ws)) return reject('MESSAGE_RATE');
      let message;
      try { message = JSON.parse(raw); } catch { return reject('INVALID_JSON'); }
      if (typeof message?.event !== 'string') return reject('INVALID_EVENT');
      if (message.event === 'connected') return;
      if (message.event === 'start') {
        const format = message.start?.media_format;
        if (session.streamID || typeof message.stream_id !== 'string' || message.stream_id.length > 256 || !message.stream_id || message.start?.client_state !== session.clientState || (session.callID && message.start?.call_control_id !== session.callID)) return reject('INVALID_START');
        if (format?.encoding !== 'PCMU' || format.sample_rate !== 8000 || format.channels !== 1) return reject('INVALID_FORMAT');
        if (!bindCallID(session, message.start?.call_control_id)) {
          if (!session.ended) reject('INVALID_START');
          return;
        }
        session.streamID = message.stream_id;
        session.mediaRestarted = false;
        clearTimeout(session.streamTimer); clearTimeout(session.mediaRestartTimer);
        session.mediaRestartTimer = null;
        maybeConnected(session); return;
      }
      if (!session.streamID || message.stream_id !== session.streamID) return reject('STREAM_MISMATCH');
      if (message.event === 'stop') { lostMedia(session, ws, 'MEDIA_DISCONNECTED', { awaitRemoteEnd: true }); return; }
      if (message.event === 'error') { lostMedia(session, ws, 'MEDIA_DISCONNECTED'); return; }
      if (message.event !== 'media' || message.media?.track === 'outbound') return;
      if (message.media?.track !== 'inbound') return reject('INVALID_TRACK');
      const chunk = Number(message.media.chunk);
      if (!Number.isSafeInteger(chunk) || chunk < 0) return reject('INVALID_CHUNK');
      if (chunk <= session.lastChunk || session.reorder.has(chunk)) return;
      let bytes;
      try { bytes = decodeAudio(message.media.payload, limits.maxPCMUBytes); } catch { return reject('INVALID_PAYLOAD'); }
      if (session.reorder.size === INBOUND_REORDER_PACKETS) {
        // At capacity, release only the earliest packet, including the new arrival.
        // The rest keep their original timer and can still be reordered.
        stats.earlyFlushes += 1;
        const earliest = Math.min(...session.reorder.keys());
        if (chunk < earliest) { forwardInbound(session, chunk, bytes); return; }
        const first = session.reorder.get(earliest);
        session.reorder.delete(earliest);
        forwardInbound(session, earliest, first);
        if (session.ended) return;
      }
      session.reorder.set(chunk, bytes);
      stats.reorderHighWater = Math.max(stats.reorderHighWater, session.reorder.size);
      if (!session.reorderTimer) {
        session.reorderStartedAt = Date.now();
        session.reorderTimer = setTimeout(() => flushInbound(session), INBOUND_REORDER_MS);
      }
    });
    ws.on('close', () => lostMedia(session, ws, 'MEDIA_DISCONNECTED', { awaitRemoteEnd: true }));
  }
  function recoveryRoute(path, headers) {
    const match = SESSION_PATH.exec(path);
    if (!match || !UUID.test(match[1])) return null;
    const action = match[2]?.toLowerCase();
    const session = sessions.get(match[1].toLowerCase());
    if (!config.configured || !healthy) return { status: 503, error: 'STORAGE_UNAVAILABLE' };
    if (!session?.recoveryTokenHash) return { status: 404, error: 'SESSION_NOT_FOUND' };
    const token = RECOVERY_BEARER.exec(headers.authorization)?.[1];
    const digest = token && createHash('sha256').update(token).digest();
    if (!digest || !timingSafeEqual(digest, Buffer.from(session.recoveryTokenHash, 'hex'))) return { status: 401, error: 'UNAUTHORIZED' };
    return { session, action };
  }
  function carrierEnding(payload, session) {
    if (payload.hangup_cause === 'time_limit') return { endReason: 'CARRIER_LIMIT', failureCode: 'CALL_DURATION_LIMIT' };
    if (session.answered && payload.hangup_source === 'callee' && (payload.hangup_cause == null || payload.hangup_cause === 'normal_clearing')) {
      return { endReason: 'REMOTE_END' };
    }
    if (['timeout', 'no_answer'].includes(payload.hangup_cause)) return { endReason: 'PROVIDER_ENDED', failureCode: 'CALL_SETUP_TIMEOUT' };
    return { endReason: 'PROVIDER_ENDED' };
  }
  function http({ method, path, headers, body = Buffer.alloc(0) }) {
    const reply = (status, body) => ({ status, body });
    try {
      const route = recoveryRoute(path, headers);
      if (route) {
        if (route.status) return reply(route.status, { error: route.error });
        const { session, action } = route;
        if ((action === 'end' && method !== 'POST') || (!action && method !== 'GET') || action === 'socket') {
          return reply(404, { error: 'NOT_FOUND' });
        }
        checkRecoveryDeadline(session);
        if (action === 'end' && Date.now() < session.expiresAt) finish(session, undefined, { endReason: 'LOCAL_END' });
        return reply(200, stateEnvelope(session));
      }
      if (method === 'GET' && path === '/v1/calls/config') {
        let access;
        try { access = callingAccess(headers); } catch { return reply(503, { error: 'STORAGE_UNAVAILABLE' }); }
        if (!access) return reply(401, { error: 'UNAUTHORIZED' });
        if (!ready()) return reply(200, { configured: false });
        return reply(200, { configured: true, fromNumber: config.fromNumber,
          ...(config.destinationPolicy === 'eu' ? { destinationPolicy: 'eu' } : {}) });
      }
      const oauthResponse = telnyxOAuth({ method, path, headers, body });
      if (oauthResponse) return oauthResponse;
      if (method !== 'POST' || path !== '/v1/telnyx/webhooks') return reply(404, { error: 'NOT_FOUND' });
      if (!config.configured) return reply(503, { error: 'NOT_CONFIGURED' });
      if (body.length > limits.maxWebhookBytes) return reply(413, { error: 'TOO_LARGE' });
      if (!verifyTelnyx(headers, body, config.publicKey)) return reply(401, { error: 'INVALID_SIGNATURE' });
      const event = JSON.parse(body)?.data;
      if (!event || typeof event.id !== 'string' || event.id.length > 256 || typeof event.event_type !== 'string') return reply(400, { error: 'INVALID_EVENT' });
      const payload = event.payload;
      const session = [...sessions.values()].find(s => s.clientState === payload?.client_state);
      if (!session || (payload.connection_id && payload.connection_id !== config.connectionID) || !bindCallID(session, payload.call_control_id)) return reply(409, { error: 'CALL_CORRELATION_FAILED' });
      if (event.event_type === 'call.hangup') {
        const { endReason, failureCode } = carrierEnding(payload, session);
        finish(session, session.recoveryTokenHash ? failureCode : undefined, { remoteEnded: true, endReason });
      }
      else if (session.ended) {
        if (!session.awaitingRemoteEnd) track(hangup(session));
      }
      else if (event.event_type === 'call.answered' && !session.answered) {
        session.answered = true;
        if (session.recoveryTokenHash) {
          clearTimeout(session.setupTimer);
          log({ event: 'CALL_ANSWERED', requestID: session.requestID, elapsedMs: Date.now() - session.createdAt });
          persist(session);
          if (!session.streamID) state(session, 'preparing');
          if (!session.media) armMediaRecovery(session);
        }
        maybeConnected(session);
      }
      else if (event.event_type === 'call.initiated' && session.state !== 'connected' && !(session.recoveryTokenHash && session.answered)) state(session, 'ringing');
      else if (session.recoveryTokenHash && session.answered && !session.media
        && ['streaming.failed', 'streaming.stopped'].includes(event.event_type)) armMediaRecovery(session, limits.mediaCloseGraceMs);
      return reply(200, { received: true });
    } catch { return reply(400, { error: 'INVALID_REQUEST' }); }
  }
  function upgrade({ path, headers }) {
    const route = recoveryRoute(path, headers);
    if (route) {
      if (route.status) return route;
      if (route.action !== 'socket') return { status: 404 };
      if (shuttingDown || clients.size >= limits.maxSockets) return { status: 503 };
      return { status: 101, resume: route.session };
    }
    if (clients.size >= limits.maxSockets) return { status: 429 };
    if (path === '/v1/calls/socket') {
      if (!ready()) return { status: 503 };
      let access;
      try { access = callingAccess(headers); } catch { return { status: 503 }; }
      return access ? { status: 101, access } : { status: 401 };
    }
    if (!config.configured || !healthy || shuttingDown) return { status: 503 };
    const session = [...sessions.values()].find(s => s.streamURL === `${config.publicURL.replace('https:', 'wss:')}${path}`);
    if (!session || session.ended || session.media || (session.recoveryTokenHash && session.answered
      ? Date.now() >= session.expiresAt : Date.now() - session.createdAt > limits.setupMs)
      || !verifyTelnyx(headers, session.streamURL, config.publicKey)) return { status: 401 };
    return { status: 101, session };
  }
  function accept(ws, route) {
    clients.add(ws);
    ws.on('error', () => { if (ws.session) phoneLost(ws.session, ws, 'SOCKET_ERROR'); else if (route.session) lostMedia(route.session, ws, 'SOCKET_ERROR'); });
    ws.on('close', () => clients.delete(ws));
    if (route.session) mediaConnection(ws, route.session); else phoneConnection(ws, route.access, route.resume);
  }
  async function recover() {
    if (recoveryPromise) return recoveryPromise;
    const now = Date.now();
    // One bounded provider request per invocation. Old expired IDs remain in
    // the replay ledger but cannot cause a seven-day startup cleanup queue.
    const session = [...sessions.values()].filter(s => s.ended && s.callID && !s.hangupAcknowledged && !s.hangupTask && !s.awaitingRemoteEnd && s.expiresAt > now && s.recoveryAfter <= now)
      .sort((a, b) => a.recoveryAfter - b.recoveryAfter || a.createdAt - b.createdAt)[0];
    if (session) {
      recoveryPromise = hangup(session);
      try { await recoveryPromise; } finally { recoveryPromise = null; }
    }
    scheduleMaintenance();
  }
  async function expire() {
    connections.expire();
    for (const session of sessions.values()) {
      if (session.recoveryTokenHash) checkRecoveryDeadline(session);
      else if (!session.ended && Date.now() >= session.expiresAt) finish(session, 'CALL_DURATION_LIMIT');
    }
    await recover();
    await Promise.allSettled([...pending]);
  }
  return {
    http, upgrade, accept, clients, recover, expire,
    close() {
      if (closePromise) return closePromise;
      shuttingDown = true;
      closePromise = (async () => {
        for (const session of sessions.values()) {
          if (session.restored && session.ended && session.expiresAt <= Date.now()) continue;
          if (session.recoveryTokenHash && session.answered && !session.ended) {
            if (session.phone) phoneLost(session, session.phone, 'GATEWAY_RESTART');
            stopMedia(session, 1012);
            clearTimeout(session.disconnectTimer); clearTimeout(session.mediaRestartTimer);
          } else finish(session);
        }
        for (const ws of clients) if (!ws.session) closeSocket(ws);
        await Promise.allSettled([...pending]);
        await Promise.allSettled([...pending]);
        await Promise.all([...clients].map(ws => new Promise(resolve => {
          if (ws.readyState === 3) resolve();
          else { ws.once('close', resolve); closeSocket(ws); }
        })));
      })();
      return closePromise;
    }
  };
}
