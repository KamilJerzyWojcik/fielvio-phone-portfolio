import { mkdirSync, readFileSync, openSync, closeSync, writeFileSync, fsyncSync, renameSync, existsSync, statSync } from 'node:fs';
import { join } from 'node:path';
import { loadRecords, persistentRecord } from './request-records.js';

// Single-process durable reservation, committed before POST /calls. No audio,
// phone numbers, translation keys, transcripts or installation token are stored.
export class RequestJournal {
  constructor(directory, { retentionMs, maxRecords }, now = Date.now()) {
    this.directory = directory;
    this.path = join(directory, 'requests.json');
    this.maxRecords = maxRecords;
    mkdirSync(directory, { recursive: true, mode: 0o700 });
    this.records = new Map();
    if (existsSync(this.path)) {
      if (statSync(this.path).size > 16 * 1024 * 1024) throw new Error('STATE_INVALID');
      this.records = loadRecords(JSON.parse(readFileSync(this.path, 'utf8')), { retentionMs, maxRecords }, now);
    }
    this.flush();
  }

  save(record) {
    this.records.set(record.requestID, persistentRecord(this.records, record, this.maxRecords));
    this.flush();
  }

  flush() {
    const temporary = `${this.path}.tmp`;
    const file = openSync(temporary, 'w', 0o600);
    try { writeFileSync(file, JSON.stringify([...this.records.values()])); fsyncSync(file); }
    finally { closeSync(file); }
    renameSync(temporary, this.path);
    const directory = openSync(this.directory, 'r');
    try { fsyncSync(directory); } finally { closeSync(directory); }
  }
}
