// This table shares the installation Durable Object with the existing call ledger.
export class SQLiteTelnyxConnections {
  constructor(storage) {
    this.storage = storage;
    this.storage.sql.exec(`
      CREATE TABLE IF NOT EXISTS telnyx_connections (
        connection_id TEXT PRIMARY KEY,
        retained_until INTEGER NOT NULL,
        record TEXT NOT NULL
      );
      CREATE INDEX IF NOT EXISTS telnyx_connections_retention ON telnyx_connections (retained_until);
    `);
  }

  get(id) {
    const row = this.storage.sql.exec('SELECT record FROM telnyx_connections WHERE connection_id = ?', id).toArray()[0];
    return row && JSON.parse(row.record);
  }

  put(id, row) {
    this.storage.sql.exec(`
      INSERT INTO telnyx_connections (connection_id, retained_until, record) VALUES (?, ?, ?)
      ON CONFLICT(connection_id) DO UPDATE SET retained_until = excluded.retained_until, record = excluded.record
    `, id, row.retainedUntil, JSON.stringify(row));
  }

  remove(id) {
    this.storage.sql.exec('DELETE FROM telnyx_connections WHERE connection_id = ?', id);
  }

  prune(now) {
    this.storage.sql.exec('DELETE FROM telnyx_connections WHERE retained_until <= ?', now);
  }

  count() {
    return this.storage.sql.exec('SELECT COUNT(*) AS count FROM telnyx_connections').one().count;
  }

  nextExpiry() {
    return this.storage.sql.exec('SELECT MIN(retained_until) AS retained_until FROM telnyx_connections').one().retained_until;
  }
}
