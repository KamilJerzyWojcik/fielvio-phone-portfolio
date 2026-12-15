import { createPublicKey } from 'node:crypto';
import { Buffer } from 'node:buffer';
import { resolve } from 'node:path';

export const E164 = /^\+[1-9]\d{7,14}$/;
export const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
export const MAX_SETUP_MS = 120000;
export const MAX_CALL_MS = 3600000;
export const PROVIDER_TIMEOUT_MS = 8000;

export function loadConfig(env = process.env) {
  const errors = [];
  const required = name => { const value = env[name]?.trim() || ''; if (!value) errors.push(name); return value; };
  const apiKey = required('TELNYX_API_KEY');
  const connectionID = required('TELNYX_CONNECTION_ID');
  const fromNumber = required('TELNYX_FROM_NUMBER');
  const token = required('CALLS_CLIENT_TOKEN');
  const rawPublic = required('TELNYX_PUBLIC_KEY');
  const rawURL = required('CALLS_PUBLIC_URL');
  const destinationPolicy = env.CALLS_DESTINATION_POLICY?.trim() || 'numbers';
  if (destinationPolicy !== 'numbers' && destinationPolicy !== 'eu') errors.push('CALLS_DESTINATION_POLICY');
  if (!E164.test(fromNumber)) errors.push('TELNYX_FROM_NUMBER');
  if (token.length < 32 || token.length > 256 || /\s/.test(token)) errors.push('CALLS_CLIENT_TOKEN');
  let publicURL, publicKey;
  try {
    const url = new URL(rawURL);
    if (url.protocol !== 'https:' || url.username || url.password || url.pathname !== '/' || url.search || url.hash) throw new Error();
    publicURL = url.origin;
  } catch { errors.push('CALLS_PUBLIC_URL'); }
  try {
    if (rawPublic.startsWith('-----BEGIN PUBLIC KEY-----')) publicKey = createPublicKey(rawPublic.replaceAll('\\n', '\n'));
    else {
      const raw = Buffer.from(rawPublic, /^[a-f\d]{64}$/i.test(rawPublic) ? 'hex' : 'base64');
      if (raw.length !== 32) throw new Error();
      publicKey = createPublicKey({ key: Buffer.concat([Buffer.from('302a300506032b6570032100', 'hex'), raw]), format: 'der', type: 'spki' });
    }
    if (publicKey.asymmetricKeyType !== 'ed25519') throw new Error();
  } catch { errors.push('TELNYX_PUBLIC_KEY'); }
  const allowedNumbers = new Set((env.CALLS_ALLOWED_NUMBERS ?? '').split(',').map(value => value.trim()).filter(Boolean));
  if (destinationPolicy === 'numbers' && (!allowedNumbers.size || [...allowedNumbers].some(value => !E164.test(value)))) {
    errors.push('CALLS_ALLOWED_NUMBERS');
  }
  const integer = (name, fallback, min, max) => {
    const raw = env[name] ?? String(fallback);
    const value = Number(raw);
    if (!/^\d+$/.test(raw) || !Number.isSafeInteger(value) || value < min || value > max) { errors.push(name); return fallback; }
    return value;
  };
  const maxCallSeconds = integer('CALLS_MAX_DURATION_SECONDS', 600, 30, MAX_CALL_MS / 1000);
  const setupSeconds = integer('CALLS_SETUP_TIMEOUT_SECONDS', 45, 10, MAX_SETUP_MS / 1000);
  const port = integer('PORT', 8080, 1, 65535);
  const clientID = env.TELNYX_OAUTH_CLIENT_ID?.trim() || '';
  const clientSecret = env.TELNYX_OAUTH_CLIENT_SECRET?.trim() || '';
  const numberID = env.TELNYX_OAUTH_NUMBER_ID?.trim() || '';
  const signingKey = env.CALLS_OAUTH_SIGNING_KEY?.trim() || '';
  const refreshKey = env.CALLS_OAUTH_REFRESH_KEY?.trim() || '';
  const oauth = errors.length === 0 && [clientID, clientSecret].every(value => /^[\x21-\x7e]{1,256}$/.test(value)) &&
    [numberID, connectionID].every(value => /^[A-Za-z0-9_-]{1,128}$/.test(value)) && /^[a-f0-9]{64}$/i.test(signingKey)
    ? { clientID, clientSecret, numberID, signingKey: Buffer.from(signingKey, 'hex'),
        refreshKey: /^[a-f0-9]{64}$/i.test(refreshKey) ? Buffer.from(refreshKey, 'hex') : null } : null;
  return { configured: errors.length === 0, errors: [...new Set(errors)], apiKey, connectionID, fromNumber, token, publicKey, publicURL, destinationPolicy, allowedNumbers, oauth,
    stateDirectory: resolve(env.CALLS_STATE_DIR || './data'), port, host: env.HOST || '0.0.0.0',
    limits: { maxWebhookBytes: 65536, maxCallMs: maxCallSeconds * 1000, setupMs: setupSeconds * 1000, startMs: 10000, streamStartMs: 10000, providerTimeoutMs: PROVIDER_TIMEOUT_MS, recoveryRetryMs: 30000, cleanupMs: 9000, mediaCloseGraceMs: 750, maxFrameBytes: 16000, maxPCMBytes: 9600, maxPCMUBytes: 1600, audioQueueBytes: 16000, maxBufferedBytes: 128000, heartbeatMs: 15000, retentionMs: 7 * 86400000, maxRecords: 10000, maxSockets: 8, maxMessagesPerSecond: 120 } };
}
