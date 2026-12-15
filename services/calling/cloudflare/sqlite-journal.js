import { loadRecords, persistentRecord } from '../src/request-records.js';

export class SQLiteJournal {
  constructor(storage, limits) {
    this.storage = storage; this.limits = limits; this.alarmWork = Promise.resolve();
    storage.sql.exec('CREATE TABLE IF NOT EXISTS call_requests (request_id TEXT PRIMARY KEY, created_at INTEGER NOT NULL, record TEXT NOT NULL)');
    const rows = storage.sql.exec('SELECT record FROM call_requests LIMIT ?', limits.maxRecords + 1).toArray();
    this.records = loadRecords(rows.map(row => JSON.parse(row.record)), limits);
    storage.sql.exec('DELETE FROM call_requests WHERE created_at <= ?', Date.now() - limits.retentionMs);
  }
  save(record) {
    const value = persistentRecord(this.records, record, this.limits.maxRecords);
    this.storage.sql.exec('INSERT INTO call_requests (request_id, created_at, record) VALUES (?, ?, ?) ON CONFLICT(request_id) DO UPDATE SET record=excluded.record', value.requestID, value.createdAt, JSON.stringify(value));
    this.records.set(value.requestID, value);
  }
  arm(next) {
    // Only runtime I/O: the common service chooses the immutable deadline.
    this.alarmWork = this.alarmWork.then(() => next ? this.storage.setAlarm(next) : this.storage.deleteAlarm());
    return this.alarmWork;
  }
  async sync() { await this.alarmWork; await this.storage.sync(); }
}
