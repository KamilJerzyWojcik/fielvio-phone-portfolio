import { createHmac, randomBytes, timingSafeEqual, verify } from 'node:crypto';
import { Buffer } from 'node:buffer';

export function authorized(headers, token) {
  if (!token || typeof headers.authorization !== 'string') return false;
  const actual = Buffer.from(headers.authorization);
  const expected = Buffer.from(`Bearer ${token}`);
  return actual.length === expected.length && timingSafeEqual(actual, expected);
}

export const MAX_PHONE_GRANT_SECONDS = 3600;

function phoneGrantSignature(config, expiration, nonce) {
  return createHmac('sha256', config.oauth.signingKey).update(JSON.stringify([
    'captionvox-calls-v1', config.publicURL, config.oauth.clientID, config.oauth.numberID,
    config.connectionID, config.fromNumber, expiration, nonce
  ])).digest('base64url');
}

export function issuePhoneGrant(config, expiresAt) {
  const nonce = randomBytes(16).toString('base64url');
  return `cvx1.${expiresAt}.${nonce}.${phoneGrantSignature(config, expiresAt, nonce)}`;
}

export function phoneAccess(headers, config, now = Math.floor(Date.now() / 1000)) {
  if (authorized(headers, config.token)) return { expiresAt: Infinity };
  if (!config.oauth || typeof headers.authorization !== 'string') return null;
  const match = /^Bearer cvx1\.(\d{1,12})\.([A-Za-z0-9_-]{22})\.([A-Za-z0-9_-]{43})$/.exec(headers.authorization);
  if (!match) return null;
  const expiresAt = Number(match[1]);
  if (expiresAt <= now || expiresAt > now + MAX_PHONE_GRANT_SECONDS) return null;
  const expected = phoneGrantSignature(config, expiresAt, match[2]);
  return timingSafeEqual(Buffer.from(match[3]), Buffer.from(expected)) ? { expiresAt } : null;
}

export function verifyTelnyx(headers, exactPayload, key, now = Date.now()) {
  const timestamp = headers['telnyx-timestamp'];
  const signature = headers['telnyx-signature-ed25519'];
  if (typeof timestamp !== 'string' || !/^\d{10}$/.test(timestamp) || Math.abs(now / 1000 - Number(timestamp)) > 300 || typeof signature !== 'string') return false;
  try {
    const bytes = Buffer.from(signature, 'base64');
    if (bytes.length !== 64 || bytes.toString('base64') !== signature) return false;
    const body = Buffer.isBuffer(exactPayload) ? exactPayload : Buffer.from(exactPayload);
    return verify(null, Buffer.concat([Buffer.from(`${timestamp}|`), body]), key, bytes);
  } catch { return false; }
}
