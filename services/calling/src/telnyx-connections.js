import { Buffer } from 'node:buffer';
import { createCipheriv, createDecipheriv, createHmac, randomBytes } from 'node:crypto';

const AUTHORIZATION = /^Bearer (fp2_[A-Za-z0-9_-]{43})$/;
const PENDING_SECONDS = 5 * 60;
const RENEW_BELOW_SECONDS = 5 * 60;
const RETENTION_SECONDS = 30 * 86400;
const MAX_CONNECTIONS = 1024;
const MAX_SIMULTANEOUS_RENEWALS = 4;

const now = () => Math.floor(Date.now() / 1000);
const ok = body => ({ status: 200, body });
const fail = (status, error) => ({ status, body: { error } });
const unauthorized = () => fail(401, 'UNAUTHORIZED');
const reauthorize = () => fail(409, 'TELNYX_REAUTH_REQUIRED');
const invalid = () => fail(400, 'INVALID_OAUTH_REQUEST');

export function createTelnyxConnections(config, store, onChanged) {
  const refreshKey = config.oauth?.refreshKey;
  const enabled = Boolean(refreshKey && store);
  const deriveKey = purpose => createHmac('sha256', refreshKey).update(purpose).digest();
  const digestKey = enabled ? deriveKey('fielvio-phone-calls-v2-connection-id') : null;
  const encryptionKey = enabled ? deriveKey('fielvio-phone-calls-v2-refresh') : null;
  const activeRenewals = new Map();
  const installation = JSON.stringify(['fielvio-phone-calls-v2', config.publicURL,
    config.oauth?.clientID, config.oauth?.numberID, config.connectionID, config.fromNumber]);

  function connectionID(token) {
    return createHmac('sha256', digestKey).update(installation).update(token).digest('hex');
  }

  function requestID(headers) {
    const match = AUTHORIZATION.exec(headers.authorization ?? '');
    return enabled && match ? connectionID(match[1]) : null;
  }

  function seal(id, refreshToken) {
    if (!refreshToken) return null;
    const nonce = randomBytes(12);
    const cipher = createCipheriv('aes-256-gcm', encryptionKey, nonce);
    cipher.setAAD(Buffer.from(id, 'hex'));
    const encrypted = Buffer.concat([cipher.update(refreshToken, 'utf8'), cipher.final()]);
    return Buffer.concat([nonce, cipher.getAuthTag(), encrypted]).toString('base64url');
  }

  function open(id, sealed) {
    const bytes = Buffer.from(sealed, 'base64url');
    const decipher = createDecipheriv('aes-256-gcm', encryptionKey, bytes.subarray(0, 12));
    decipher.setAAD(Buffer.from(id, 'hex'));
    decipher.setAuthTag(bytes.subarray(12, 28));
    return Buffer.concat([decipher.update(bytes.subarray(28)), decipher.final()]).toString('utf8');
  }

  function save(id, row) {
    store.put(id, row);
    onChanged();
  }

  function remove(id) {
    store.remove(id);
    onChanged();
  }

  function live(id) {
    const row = id && store.get(id);
    return row?.retainedUntil > now() ? row : null;
  }

  function startApproval({ expiresAt, refreshToken }) {
    const time = now();
    store.prune(time);
    if (store.count() >= MAX_CONNECTIONS) return fail(429, 'RATE_LIMIT');
    const connectionToken = `fp2_${randomBytes(32).toString('base64url')}`;
    const id = connectionID(connectionToken);
    const selectionExpiresAt = Math.min(time + PENDING_SECONDS, expiresAt);
    save(id, { confirmed: false, expiresAt, retainedUntil: selectionExpiresAt, refresh: seal(id, refreshToken) });
    return ok({ numbers: [{ number: config.fromNumber }], connectionToken, selectionExpiresAt });
  }

  const connection = row => ok({ fromNumber: config.fromNumber, expiresAt: row.expiresAt });

  function confirm(id, body) {
    let input;
    try { input = JSON.parse(body); } catch { return invalid(); }
    if (input?.number !== config.fromNumber) return invalid();
    const row = store.get(id);
    if (!row) return unauthorized();
    if (row.expiresAt <= now() || row.retainedUntil <= now()) return reauthorize();
    if (!row.confirmed) {
      row.confirmed = true;
      row.retainedUntil = now() + RETENTION_SECONDS;
      save(id, row);
    }
    return connection(row);
  }

  async function refresh(id, row, renewProvider, providerAllowsNumber) {
    const refreshToken = open(id, row.refresh);
    let token;
    try { token = await renewProvider(refreshToken); }
    catch { return fail(502, 'OAUTH_PROVIDER_UNAVAILABLE'); }
    const current = live(id);
    // A disconnect can run while either request is in flight. Never recreate its row.
    if (!current) return unauthorized();
    if (!token) {
      remove(id);
      return reauthorize();
    }
    if (token.refreshToken) {
      // Rotation may invalidate the old credential before eligibility can be checked.
      // Preserve the replacement but keep the original grant's remaining validity.
      current.refresh = seal(id, token.refreshToken);
      store.put(id, current);
    }
    let eligible;
    try { eligible = await providerAllowsNumber(token.accessToken); }
    catch { return fail(502, 'OAUTH_PROVIDER_UNAVAILABLE'); }
    const verified = live(id);
    if (!verified) return unauthorized();
    if (!eligible) {
      remove(id);
      return reauthorize();
    }
    if (token.expiresAt <= now()) return fail(502, 'OAUTH_PROVIDER_UNAVAILABLE');
    verified.expiresAt = token.expiresAt;
    verified.retainedUntil = now() + RETENTION_SECONDS;
    save(id, verified);
    return connection(verified);
  }

  function renew(id, renewProvider, providerAllowsNumber) {
    const row = store.get(id);
    if (!row) return unauthorized();
    if (row.retainedUntil <= now()) return reauthorize();
    if (!row.confirmed) return unauthorized();
    if (row.expiresAt > now() + RENEW_BELOW_SECONDS) return connection(row);
    if (!row.refresh) {
      if (row.expiresAt > now()) return connection(row);
      remove(id);
      return reauthorize();
    }
    if (activeRenewals.has(id)) return activeRenewals.get(id);
    if (activeRenewals.size >= MAX_SIMULTANEOUS_RENEWALS) return fail(429, 'RATE_LIMIT');
    const renewal = refresh(id, row, renewProvider, providerAllowsNumber)
      .finally(() => activeRenewals.delete(id));
    activeRenewals.set(id, renewal);
    return renewal;
  }

  function accessByID(id) {
    const row = live(id);
    return row?.confirmed && row.expiresAt > now() ? { connectionID: id, expiresAt: row.expiresAt } : null;
  }

  return {
    enabled, startApproval,
    access: headers => accessByID(requestID(headers)),
    accessByID,
    expire: () => store?.prune(now()),
    nextExpiry: () => store?.nextExpiry(),
    handle(action, headers, body, renewProvider, providerAllowsNumber) {
      if (!enabled) return fail(503, 'OAUTH_NOT_CONFIGURED');
      const id = requestID(headers);
      if (!id) return unauthorized();
      if (action === 'confirm') return confirm(id, body);
      if (action === 'renew') return renew(id, renewProvider, providerAllowsNumber);
      remove(id);
      return { status: 204 };
    }
  };
}
