// Native mecari runtime: loads the Emscripten .wasm once and serves JSON Lines
// on stdin/stdout, so callers pay the model load cost once per process.
//
// Usage: node mecari_runtime.mjs WASM_DIR MODEL_ID MODEL_PATH [ALIGNER_PATH]
//   stdin : {"id": 1, "text": "..."}\n  (one JSON object per line)
//   stdout: {"id": 1, "tokens": [...]}\n or {"id": 1, "error": "..."}\n

import {createRequire} from 'node:module';
import {readFileSync} from 'node:fs';
import path from 'node:path';
import readline from 'node:readline';

const [, , wasmDir, modelId, modelPath, alignerPath] = process.argv;
if (!wasmDir || !modelId || !modelPath) {
  process.stderr.write('usage: mecari_runtime.mjs WASM_DIR MODEL_ID MODEL_PATH [ALIGNER_PATH]\n');
  process.exit(2);
}

const require = createRequire(import.meta.url);
const gluePath = path.join(wasmDir, 'mecari_wasm_wrapper.js');
// Emscripten MODULARIZE default output is CommonJS exporting loadMecariWasm.
const glue = require(gluePath);
const loadMecariWasm = glue.default ?? glue;

const wasm = await loadMecariWasm({
  locateFile: (f) => path.join(wasmDir, f),
});

// HEAPU8 is invalidated when wasm memory grows, so re-read it per call.
function withBytes(bytes, fn) {
  const ptr = wasm.AllocBuffer(bytes.byteLength);
  if (!ptr) throw new Error(`out of wasm memory for ${bytes.byteLength} bytes`);
  try {
    wasm.HEAPU8.set(bytes, ptr);
    return fn(ptr, bytes.byteLength);
  } finally {
    wasm.FreeBuffer(ptr);
  }
}

function check(status, what) {
  if (!status.ok) throw new Error(`${what}: ${status.message}`);
}

const engine = new wasm.MecariWebDemoEngine();
const {MecariWebDemoEngine} = wasm;

// Stream the .bin.xz in chunks so the decoder never holds the whole file.
{
  const compressed = readFileSync(modelPath);
  const dec = new wasm.StreamingXzDecompressor();
  const chunk = 1 << 20;
  for (let off = 0; off < compressed.byteLength; off += chunk) {
    const slice = compressed.subarray(off, Math.min(off + chunk, compressed.byteLength));
    withBytes(slice, (ptr, len) => check(dec.feedChunkPtr(ptr, len), 'decompress'));
  }
  check(engine.loadModelFromDecompressor(modelId, dec), 'loadModel');
  dec.delete();
}

if (alignerPath) {
  const bytes = readFileSync(alignerPath);
  withBytes(bytes, (ptr, len) => check(engine.loadPronAlignerBytesPtr(ptr, len), 'loadPronAligner'));
}

function analyze(text) {
  const result = engine.analyze(modelId, text);
  check(result.status, 'analyze');
  const analysis = result.value;
  const tokens = [];
  const vector = analysis.tokens;
  for (let i = 0; i < vector.size(); i++) {
    const token = vector.get(i);
    const parts = [];
    const partsVector = token.pronParts;
    let moras = 0;
    for (let j = 0; j < partsVector.size(); j++) {
      const part = partsVector.get(j);
      // countMoras is authoritative for ー/っ/ゃ and special prons.
      const partMoras = MecariWebDemoEngine.isSpecialPronunciation(part.pronunciation)
        ? 0
        : MecariWebDemoEngine.countMoras(part.pronunciation);
      moras += partMoras;
      parts.push({
        pronunciation: part.pronunciation,
        hasAccent: part.hasAccent,
        phraseStart: part.phraseStart,
        accentType: part.accentType,
        isForeignScript: part.isForeignScript,
        moras: partMoras,
      });
    }
    partsVector.delete();
    tokens.push({
      surface: token.surface,
      normalizedSurface: token.normalizedSurface,
      leadingWhitespace: token.leadingWhitespace,
      origByteBegin: token.origByteBegin,
      origByteEnd: token.origByteEnd,
      isSemiotic: token.isSemiotic,
      moras,
      pronParts: parts,
    });
    token.delete();
  }
  vector.delete();
  analysis.delete();
  result.delete();
  return tokens;
}

const rl = readline.createInterface({input: process.stdin, crlfDelay: Infinity});
rl.on('line', (line) => {
  const trimmed = line.trim();
  if (!trimmed) return;
  let request;
  try {
    request = JSON.parse(trimmed);
  } catch (err) {
    process.stdout.write(JSON.stringify({id: null, error: `bad json: ${err.message}`}) + '\n');
    return;
  }
  try {
    process.stdout.write(
      JSON.stringify({id: request.id, tokens: analyze(request.text)}) + '\n',
    );
  } catch (err) {
    process.stdout.write(JSON.stringify({id: request.id, error: String(err.message ?? err)}) + '\n');
  }
});
