// Self-check for engine.js. Run: node check.mjs
import assert from 'node:assert/strict';
import { detectPitch, reversals, describe, learn, wordStyles } from './engine.js';

// Pitch: a known tone comes back within 2 Hz; silence and noise come back as 0.
// The app records at 16 kHz with 1024 samples; the other rates guard the maths.
const tone = (hz, sr, n = 2048) => Float32Array.from({ length: n }, (_, i) => 0.2 * Math.sin((2 * Math.PI * hz * i) / sr));
for (const [hz, sr, n] of [[110, 48000], [220, 48000], [330, 44100], [95, 44100], [85, 16000, 1024], [180, 16000, 1024], [410, 16000, 1024]]) {
  const got = detectPitch(tone(hz, sr, n), sr);
  assert(Math.abs(got - hz) < 2, `${hz} Hz at ${sr} detected as ${got}`);
}
// A voice-like tone with strong harmonics must not be read an octave off.
const rich = Float32Array.from({ length: 2048 }, (_, i) => [1, 0.8, 0.6, 0.4].reduce((s, a, h) => s + 0.1 * a * Math.sin((2 * Math.PI * 140 * (h + 1) * i) / 48000), 0));
assert(Math.abs(detectPitch(rich, 48000) - 140) < 2, 'harmonic tone');
assert.equal(detectPitch(new Float32Array(2048), 48000), 0, 'silence');
let seed = 1;
const noise = Float32Array.from({ length: 2048 }, () => ((seed = (seed * 16807) % 2147483647) / 2147483647 - 0.5) * 0.4);
assert.equal(detectPitch(noise, 48000), 0, 'noise');

assert.equal(reversals([0, 0.1, 0, 0.1, 0], 0.05), 3, 'nodding');
assert.equal(reversals([0, 0.01, 0, 0.01, 0.02], 0.05), 0, 'jitter');
assert.equal(reversals([0, 0.1, 0.2, 0.3], 0.05), 0, 'one slow turn');

// Fusion fixtures. hzAt(i, n) gives the pitch of frame i of n, 0 for silence.
const still = { smile: 0, browUp: 0, browDown: 0, frown: 0, eyeWide: 0, jaw: 0, yaw: 0, nod: 0, roll: 0, sw: 0.3, sh: 0.5, hand: NaN };
const talk = (n, hzAt, extra = {}) => Array.from({ length: n }, (_, i) => ({ ...still, t: i * 40, hz: hzAt(i, n), db: -30, ...extra }));
const base = {};
learn(base, describe(talk(75, i => 120 + 8 * Math.sin(i / 4))).stats);
assert(Math.abs(base.db + 30) < 0.01 && Math.abs(base.sw - 0.3) < 1e-4, 'baseline learned');

assert.equal(describe(talk(50, () => 0)), null, 'silence has no delivery');

const excited = describe(talk(75, i => 200 + 70 * Math.sin(i / 5), { db: -21, smile: 0.7, hand: 1.2, sw: 0.34 }), 16, base);
assert.equal(excited.tone, 'excited');
for (const cue of ['loudly', 'quickly', 'higher than usual', 'lots of melody']) assert(excited.voice.includes(cue), `voice: ${cue} missing from ${excited.voice}`);
assert.deepEqual(excited.face, ['smiling']);
assert.deepEqual(excited.body, ['leaning in', 'gesturing']);

const soft = describe(talk(75, () => 96, { db: -39 }), 6, base);
assert.equal(soft.tone, 'soft');
assert(soft.voice.includes('quietly') && soft.voice.includes('flat'), `soft voice: ${soft.voice}`);

const asking = describe(talk(60, (i, n) => (i < n * 0.75 ? 120 : 165)), 0, base);
assert.equal(asking.tone, 'questioning');

const halting = describe(talk(100, i => (i % 25 < 10 ? 120 : 0)), 5, base);
assert.equal(halting.tone, 'hesitant');
assert(halting.stats.pauses >= 3, 'pauses counted');

const stern = describe(talk(60, i => 118 + 6 * Math.sin(i / 3), { browDown: 0.5 }), 8, base);
assert.equal(stern.tone, 'serious');
assert.deepEqual(stern.face, ['brow furrowed']);

const nodder = describe(talk(60, i => 120 + 8 * Math.sin(i / 4)).map((f, i) => ({ ...f, nod: 0.06 * Math.sin(i / 3) })), 0, base);
assert(nodder.body.includes('nodding'), 'nod seen');

// Words: the second of three is louder and higher, the third follows a pause.
const said = [
  ...talk(10, () => 120),
  ...talk(10, () => 170, { db: -22 }).map(f => ({ ...f, t: f.t + 400 })),
  ...talk(15, () => 0).map(f => ({ ...f, t: f.t + 800 })),
  ...talk(10, () => 120).map(f => ({ ...f, t: f.t + 1400 })),
];
const [w1, w2, w3] = wordStyles(said, [399, 799, 1800], -1);
assert(w2.loud > 0.5 && w2.pitch > 0.5 && w1.loud < 0 && w1.pitch < 0, 'emphasis lands on the loud word');
assert(w3.pause && !w2.pause && !w1.pause, 'pause lands before the third word');
// A silence split across two words' windows is still one pause, marked once.
const split = wordStyles(said, [399, 799, 1100, 1300, 1800], -1).map(w => w.pause);
assert.deepEqual(split, [false, false, false, true, false], `split silence: ${split}`);

console.log('engine ok');
