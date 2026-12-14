// Speech to text on this device: Whisper, in a worker so the camera and meters
// never wait on it. Send { audio: Float32Array (16 kHz mono), timed }; it
// answers { words: [{ text, start, end }] } with times in seconds from the
// start of that audio. Without `timed` the words come back about a third
// faster and without times, which is what the live captions use.
// While loading it sends { progress: 0..100 }, then { ready: device }.
import { pipeline } from 'https://cdn.jsdelivr.net/npm/@huggingface/transformers@4.3.2';

const sizes = new Map();
let shown = -1;
function progress_callback(p) {
  if (p.status !== 'progress' || !p.total) return;
  sizes.set(p.file, [p.loaded, p.total]);
  let loaded = 0, total = 0;
  for (const [l, t] of sizes.values()) { loaded += l; total += t; }
  const percent = Math.floor((100 * loaded) / total);
  if (percent !== shown) self.postMessage({ progress: (shown = percent) });
}

const load = (device, model, dtype) => pipeline('automatic-speech-recognition', model, { device, dtype, progress_callback });

// ponytail: English only. For other languages use the models without ".en"
// and pass { language } with each call.
let asr, device = 'webgpu';
try {
  try {
    if (!(await navigator.gpu?.requestAdapter())) throw new Error('no GPU');
    // 4-bit decoder: in the app it held about 2 s a pass on an RTX 2060 shared with the
    // tracking models. The full-precision one was quicker alone but swung from 2 to 20 s
    // when the GPU was busy, and is 85 MB more to download.
    asr = await load('webgpu', 'onnx-community/whisper-base.en_timestamped', { encoder_model: 'fp32', decoder_model_merged: 'q4' });
  } catch {
    // No usable GPU: a smaller model on the CPU. Slower, and a little less accurate.
    device = 'wasm';
    asr = await load('wasm', 'onnx-community/whisper-tiny.en_timestamped', 'q8');
  }
  await asr(new Float32Array(16000), { return_timestamps: 'word' }).catch(() => {});   // warm up, so the first phrase is not the slow one
  self.postMessage({ ready: device });
} catch (e) {
  self.postMessage({ failed: String(e?.message ?? e) });
}

self.onmessage = async ({ data }) => {
  try {
    const out = await asr(data.audio, { return_timestamps: data.timed ? 'word' : false });
    self.postMessage({ words: data.timed
      ? (out.chunks ?? []).map(c => ({ text: c.text.trim(), start: c.timestamp[0], end: c.timestamp[1] }))
      : out.text.trim().split(/\s+/).map(text => ({ text })) });
  } catch (e) {
    self.postMessage({ words: [], error: String(e?.message ?? e) });
  }
};
