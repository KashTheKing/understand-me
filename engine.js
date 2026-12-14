// Loader for the delivery engine. The engine itself is hand-written
// WebAssembly in engine.wat (built to engine.wasm with `npm run build`).
// This file only copies samples into the engine's memory, calls it, and turns
// the numbers it returns into words. See engine.wat for the memory map.
//
// A frame is one sample (the app takes one every 40 ms):
//   { t: ms, hz: pitch or 0 when unvoiced, db: loudness,
//     smile, browUp, browDown, frown, eyeWide, jaw: 0..1 or NaN without a face,
//     yaw, nod, roll: head pose, sw: shoulder width, sh: shoulder-to-ear gap,
//     hand: hand speed in shoulder-widths per second, NaN without hands }

const url = new URL('./engine.wasm', import.meta.url);
const bytes = url.protocol === 'file:'
  ? await (await import('node:fs/promises')).readFile(url)   // node check.mjs
  : await (await fetch(url)).arrayBuffer();
const wasm = (await WebAssembly.instantiate(bytes, { env: { log2: Math.log2 } })).instance.exports;
const f32 = new Float32Array(wasm.memory.buffer), i32 = new Int32Array(wasm.memory.buffer);

// Byte offsets from engine.wat. BASE, OUT, TIMES and WORDS are f32 indexes.
const AUDIO = 1024, FRAMES = 16384, SCRATCH = 81920;
const BASE = 256 / 4, OUT = 320 / 4, TIMES = 90112 / 4, WORDS = 91136 / 4;
const MAX_AUDIO = 2048, MAX_FRAMES = 1024, MAX_WORDS = 256;

const FIELDS = ['t', 'hz', 'db', 'smile', 'browUp', 'browDown', 'frown', 'eyeWide', 'jaw', 'yaw', 'nod', 'roll', 'sw', 'sh', 'hand'];
const BASE_KEYS = ['st', 'db', 'sw', 'sh'];
const TONES = ['even', 'excited', 'intense', 'emphatic', 'hesitant', 'questioning', 'warm', 'serious', 'soft', 'flat'];
const VOICE = ['loudly', 'quietly', 'quickly', 'slowly', 'higher than usual', 'lower than usual', 'lots of melody', 'flat', 'rising at the end'];
const FACE = ['smiling', 'eyebrows raised', 'brow furrowed', 'frowning', 'eyes wide'];
const BODY = ['nodding', 'shaking head', 'head tilted', 'leaning in', 'leaning back', 'shrugging', 'gesturing'];

// Thresholds live in the engine's memory; read and tune them by name here.
// Mics, rooms and faces differ, so expect to adjust a few.
export const T = {};
// The empty slot after maxHz is a free one in the engine's table.
['gate', 'clarity', 'minHz', 'maxHz', , 'pauseMs', 'loudDb', 'pitchSt', 'livelySt', 'flatSt', 'riseSt',
  'fastWpm', 'slowWpm', 'smile', 'browUp', 'browDown', 'frown', 'eyeWide', 'lean', 'shrug', 'gesture', 'nod', 'shake', 'tilt',
].forEach((k, i) => Object.defineProperty(T, k, { enumerable: true, get: () => f32[i], set: v => { f32[i] = v; } }));

const bits = (flags, names) => names.filter((_, i) => flags & (1 << i));
const real = v => (Number.isFinite(v) ? v : undefined);

function putAudio(buf) {
  const b = buf.length > MAX_AUDIO ? buf.subarray(0, MAX_AUDIO) : buf;
  f32.set(b, AUDIO / 4);
  return b.length;
}

// Copies frames into the engine with times counted from the first one.
// Returns how many went in and that first time.
function putFrames(frames) {
  frames = frames.slice(-MAX_FRAMES);
  const t0 = frames[0]?.t ?? 0;
  frames.forEach((f, i) => {
    const o = FRAMES / 4 + i * 16;
    f32[o] = f.t - t0;
    f32[o + 1] = f.hz || 0;
    for (let k = 2; k < FIELDS.length; k++) f32[o + k] = f[FIELDS[k]] ?? NaN;
  });
  return [frames.length, t0];
}

const putBase = base => BASE_KEYS.forEach((k, i) => { f32[BASE + i] = base[k] ?? NaN; });

const seen = () => ({
  face: bits(i32[OUT + 2], FACE),
  body: bits(i32[OUT + 3], BODY),
  mood: f32[OUT + 12],
  gesture: !!f32[OUT + 15],
  sw: real(f32[OUT + 13]),
  sh: real(f32[OUT + 14]),
});

export const rms = buf => wasm.rms(AUDIO, putAudio(buf));

// Pitch in Hz, or 0 for silence and unpitched sound.
export const detectPitch = (buf, sampleRate, gate = T.gate) => wasm.pitch(AUDIO, putAudio(buf), sampleRate, gate);

// Direction changes bigger than `amp`. Two or more is a nod or a shake.
export function reversals(a, amp) {
  const n = Math.min(a.length, 1024);
  f32.set(a.slice(0, n), SCRATCH / 4);
  return wasm.reversals(SCRATCH, n, amp);
}

// What the face and body are doing over these frames.
export function look(frames, base = {}) {
  putBase(base);
  wasm.look(FRAMES, putFrames(frames)[0]);
  return seen();
}

// How an utterance was delivered. `base` is the speaker's usual pitch, loudness
// and posture (see learn); without one, nothing is judged "louder" or "higher".
// Returns null when nothing in the frames was voiced.
export function describe(frames, words = 0, base = {}) {
  putBase(base);
  if (!wasm.describe(putFrames(frames)[0], words)) return null;
  const [n, st, db, range, rise, wpm, pauses, energy] = f32.subarray(OUT + 4, OUT + 12);
  const voice = bits(i32[OUT + 1], VOICE);
  if (pauses) voice.push(pauses === 1 ? 'one pause' : `${pauses} pauses`);
  const v = seen();
  return {
    tone: TONES[i32[OUT]], voice, face: v.face, body: v.body,
    stats: { n, hz: 55 * 2 ** (st / 12), st, db, range, rise, wpm, pauses, energy, mood: v.mood, sw: v.sw, sh: v.sh },
  };
}

// Folds an utterance's stats into the speaker's baseline, in place.
export function learn(base, stats) {
  putBase(base);
  f32[OUT + 4] = stats.n;
  f32[OUT + 5] = stats.st;
  f32[OUT + 6] = stats.db;
  f32[OUT + 13] = stats.sw ?? NaN;
  f32[OUT + 14] = stats.sh ?? NaN;
  wasm.learn();
  BASE_KEYS.forEach((k, i) => { if (!Number.isNaN(f32[BASE + i])) base[k] = f32[BASE + i]; });
}

// Per-word emphasis against the rest of the utterance. times[i] is when word i
// ended, `start` when the first word began. Gives, per word:
//   loud and pitch in -1..1, pause: true if a silence came before it.
export function wordStyles(frames, times, start) {
  const [n, t0] = putFrames(frames);
  const count = Math.min(times.length, MAX_WORDS);
  for (let i = 0; i < count; i++) f32[TIMES + i] = times[i] - t0;
  wasm.words(n, count, start - t0);
  return times.map((_, i) => (i < count
    ? { loud: f32[WORDS + 3 * i], pitch: f32[WORDS + 3 * i + 1], pause: !!f32[WORDS + 3 * i + 2] }
    : { loud: 0, pitch: 0, pause: false }));
}
