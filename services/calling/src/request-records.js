import { UUID, MAX_SETUP_MS, MAX_CALL_MS, PROVIDER_TIMEOUT_MS } from './config.js';

export const RECOVERY_TOKEN_HASH = /^[a-f0-9]{64}$/;
const END_REASONS = new Set(['LOCAL_END', 'REMOTE_END', 'PHONE_DISCONNECTED', 'CARRIER_LIMIT', 'SETUP_FAILED', 'PROVIDER_ENDED']);
const optionalDeadline = value => value == null || (Number.isSafeInteger(value) && value > 0);

export function providerLimits(limits) {
  return { timeout_secs: Math.max(5, Math.ceil(limits.setupMs / 1000)), time_limit_secs: Math.max(30, Math.ceil(limits.maxCallMs / 1000)) };
}

export function reservationLifetime(createdAt, limits) {
  const provider = providerLimits(limits);
  const dialNotAfter = createdAt + limits.setupMs;
  // Includes the latest permitted dial start, ring timeout, connected duration,
  // and uncertainty while the provider HTTP request is in flight.
  return { dialNotAfter, expiresAt: dialNotAfter + 1000 * (provider.timeout_secs + provider.time_limit_secs) + limits.providerTimeoutMs };
}

function lifetime(record) {
  if (record.expiresAt === undefined && record.dialNotAfter === undefined) return reservationLifetime(record.createdAt, { setupMs: MAX_SETUP_MS, maxCallMs: MAX_CALL_MS, providerTimeoutMs: PROVIDER_TIMEOUT_MS });
  if (!Number.isFinite(record.expiresAt) || !Number.isFinite(record.dialNotAfter) || record.dialNotAfter < record.createdAt || record.expiresAt <= record.dialNotAfter) throw new Error('STATE_INVALID');
  return { dialNotAfter: record.dialNotAfter, expiresAt: record.expiresAt };
}

// Only lifecycle metadata crosses the persistence boundary in either runtime.
export function loadRecords(data, { maxRecords, retentionMs }, now = Date.now()) {
  if (!Array.isArray(data) || data.length > maxRecords) throw new Error('STATE_INVALID');
  const records = new Map();
  for (const record of data) {
    if (!UUID.test(record.requestID) || !Number.isFinite(record.createdAt) || typeof record.clientState !== 'string' || typeof record.streamURL !== 'string' || (record.callID !== null && typeof record.callID !== 'string') || typeof record.ended !== 'boolean' || typeof record.hangupAcknowledged !== 'boolean') throw new Error('STATE_INVALID');
    const dates = lifetime(record);
    if (record.recoveryAfter !== undefined && (!Number.isFinite(record.recoveryAfter) || record.recoveryAfter < 0)) throw new Error('STATE_INVALID');
    if (record.recoveryTokenHash !== undefined && (typeof record.recoveryTokenHash !== 'string' || !RECOVERY_TOKEN_HASH.test(record.recoveryTokenHash)
      || typeof record.answered !== 'boolean' || typeof record.hangupCommandAccepted !== 'boolean'
      || !optionalDeadline(record.disconnectDeadline) || !optionalDeadline(record.confirmationDeadline)
      || (record.endReason != null && !END_REASONS.has(record.endReason))
      || (record.failureCode != null && (typeof record.failureCode !== 'string' || !/^[A-Z0-9_]{1,100}$/.test(record.failureCode))))) throw new Error('STATE_INVALID');
    if (now - record.createdAt < retentionMs) records.set(record.requestID, { ...record, ...dates, recoveryAfter: record.recoveryAfter ?? 0 });
  }
  return records;
}

export function persistentRecord(records, record, maxRecords) {
  if (!records.has(record.requestID) && records.size >= maxRecords) throw new Error('STATE_CAPACITY');
  const { requestID, createdAt, clientState, streamURL, callID, ended, hangupAcknowledged } = record;
  return { requestID, createdAt, clientState, streamURL, callID, ended, hangupAcknowledged, ...lifetime(record), recoveryAfter: record.recoveryAfter ?? 0,
    ...(record.recoveryTokenHash ? {
      recoveryTokenHash: record.recoveryTokenHash,
      answered: Boolean(record.answered),
      disconnectDeadline: record.disconnectDeadline ?? null,
      confirmationDeadline: record.confirmationDeadline ?? null,
      hangupCommandAccepted: Boolean(record.hangupCommandAccepted),
      endReason: record.endReason ?? null,
      failureCode: record.failureCode ?? null
    } : {}) };
}
