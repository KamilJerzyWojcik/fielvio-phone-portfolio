import test from 'node:test';
import assert from 'node:assert/strict';
import { encodeMuLaw, decodeMuLaw, PhoneToPSTN, PSTNToPhone, decodeAudio } from '../src/audio.js';

function pcm(samples) {
  const out = Buffer.alloc(samples.length * 2);
  samples.forEach((sample, i) => out.writeInt16LE(sample, i * 2));
  return out;
}
function tone(hz, count = 24000) {
  return pcm(Array.from({ length: count }, (_, i) => Math.round(10000 * Math.sin(i * 2 * Math.PI * hz / 24000))));
}
function rms(bytes) {
  const samples = [...bytes.subarray(1000)].map(decodeMuLaw);
  return Math.sqrt(samples.reduce((sum, x) => sum + x * x, 0) / samples.length);
}

test('G.711 mu-law known vectors, sign, silence and saturation', () => {
  for (const [linear, encoded] of [[0, 255], [1000, 206], [-1000, 78], [32124, 128], [-32124, 0]]) {
    assert.equal(encodeMuLaw(linear), encoded);
  }
  assert.equal(decodeMuLaw(255), 0);
  assert.equal(decodeMuLaw(127), 0);
  assert.equal(decodeMuLaw(128), 32124);
  assert.equal(decodeMuLaw(0), -32124);
  for (let x = -32768; x <= 32767; x += 127) assert.ok(Math.abs(decodeMuLaw(encodeMuLaw(x)) - x) < 700);
});

test('24k PCM to 8k PCMU preserves duration and streaming boundaries', () => {
  const source = tone(1000, 4800);
  const complete = new PhoneToPSTN().push(source);
  const stream = new PhoneToPSTN();
  const chunks = [];
  for (let i = 0; i < source.length; i += 142) chunks.push(stream.push(source.subarray(i, i + 142)));
  assert.equal(complete.length, 1600);
  assert.deepEqual(Buffer.concat(chunks), complete);
  assert.ok(rms(new PhoneToPSTN().push(tone(1000))) > 6000);
  assert.ok(rms(new PhoneToPSTN().push(tone(6000))) < 200, 'anti-alias low-pass rejects above-Nyquist speech input');
});

test('8k PCMU to 24k PCM preserves duration, silence and chunk invariance', () => {
  const source = Buffer.from(Array.from({ length: 1600 }, (_, i) => encodeMuLaw(Math.round(9000 * Math.sin(i * Math.PI / 4)))));
  const complete = new PSTNToPhone().push(source);
  const stream = new PSTNToPhone();
  const chunks = [];
  for (let i = 0; i < source.length; i += 37) chunks.push(stream.push(source.subarray(i, i + 37)));
  assert.equal(complete.length, 9600);
  assert.deepEqual(Buffer.concat(chunks), complete);
  assert.deepEqual(new PSTNToPhone().push(Buffer.alloc(160, 255)), Buffer.alloc(960));
});

test('audio decoder rejects malformed, empty, odd or oversized PCM instead of coercing it', () => {
  for (const value of ['', '***', 'YQ', 'YQ==', 4, 'YQ==\n']) assert.throws(() => decodeAudio(value, 9600, true));
  assert.throws(() => decodeAudio(Buffer.alloc(9602).toString('base64'), 9600, true));
  assert.deepEqual(decodeAudio('AAA=', 9600, true), Buffer.alloc(2));
});
