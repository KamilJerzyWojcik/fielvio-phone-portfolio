import { Buffer } from 'node:buffer';
// G.711 mu-law; both external protocols carry raw audio, never WAV/RTP headers.
export function encodeMuLaw(sample) {
  const sign = sample < 0 ? 0x80 : 0;
  let magnitude = Math.min(32635, Math.abs(sample)) + 0x84;
  let exponent = 7;
  for (let mask = 0x4000; exponent > 0 && !(magnitude & mask); mask >>= 1) exponent--;
  return ~(sign | (exponent << 4) | ((magnitude >> (exponent + 3)) & 0x0f)) & 0xff;
}

export function decodeMuLaw(byte) {
  const value = (~byte) & 0xff;
  const magnitude = (((value & 0x0f) << 3) + 0x84) << ((value >> 4) & 7);
  return (value & 0x80) ? 0x84 - magnitude : magnitude - 0x84;
}

const clip = value => Math.max(-32768, Math.min(32767, Math.round(value)));
// 63-tap causal windowed-sinc filter. One owner for the 3:1 sample-rate rule.
// 3.4 kHz speech passband at 24 kHz; 31 samples (1.29 ms) group delay.
const taps = Array.from({ length: 63 }, (_, i) => {
  const x = i - 31;
  const cutoff = 3400 / 24000;
  const sinc = x === 0 ? 2 * cutoff : Math.sin(2 * Math.PI * cutoff * x) / (Math.PI * x);
  return sinc * (0.54 - 0.46 * Math.cos(2 * Math.PI * i / 62));
});
const norm = taps.reduce((sum, value) => sum + value, 0);
const coefficients = taps.map(value => value / norm);

class LowPass {
  history = new Float64Array(coefficients.length);
  index = 0;
  push(sample) {
    this.history[this.index] = sample;
    let out = 0;
    for (let i = 0; i < coefficients.length; i++) out += coefficients[i] * this.history[(this.index - i + coefficients.length) % coefficients.length];
    this.index = (this.index + 1) % coefficients.length;
    return out;
  }
}

export class PhoneToPSTN {
  filter = new LowPass();
  phase = 0;
  push(pcm) {
    if (pcm.length % 2) throw new Error('INVALID_AUDIO');
    const out = [];
    for (let i = 0; i < pcm.length; i += 2) {
      const sample = this.filter.push(pcm.readInt16LE(i));
      if (++this.phase === 3) { out.push(encodeMuLaw(clip(sample))); this.phase = 0; }
    }
    return Buffer.from(out);
  }
}

export class PSTNToPhone {
  filter = new LowPass();
  push(pcmu) {
    const out = Buffer.alloc(pcmu.length * 6);
    let offset = 0;
    for (const byte of pcmu) {
      for (let phase = 0; phase < 3; phase++) {
        out.writeInt16LE(clip(3 * this.filter.push(phase === 0 ? decodeMuLaw(byte) : 0)), offset);
        offset += 2;
      }
    }
    return out;
  }
}

export function decodeAudio(value, maxBytes, pcm = false) {
  if (typeof value !== 'string' || value.length === 0 || value.length > Math.ceil(maxBytes / 3) * 4 || !/^(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?$/.test(value)) throw new Error('INVALID_AUDIO');
  const buffer = Buffer.from(value, 'base64');
  if (buffer.length > maxBytes || buffer.toString('base64') !== value || (pcm && buffer.length % 2)) throw new Error('INVALID_AUDIO');
  return buffer;
}
