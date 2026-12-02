// Exercise the checked-in module using a real WebAssembly engine. No npm dependencies.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';

const bytes = readFileSync(new URL('./catalog/main.wasm', import.meta.url));
const manifest = JSON.parse(readFileSync(new URL('./catalog/manifest.json', import.meta.url)));
const maxPayload = 256 * 1024;
const module = new WebAssembly.Module(bytes);
assert(bytes.length <= 2 * 1024 * 1024);
assert.deepEqual(WebAssembly.Module.imports(module), []);
assert.deepEqual(WebAssembly.Module.exports(module).map(e => e.name).sort(),
  ['lazer_alloc', 'lazer_call', 'lazer_result_len', 'memory']);
const { memory, lazer_alloc, lazer_call, lazer_result_len } = new WebAssembly.Instance(module, {}).exports;
assert(memory instanceof WebAssembly.Memory);
assert.equal(memory.buffer.byteLength, 16 * 65536);
assert.throws(() => memory.grow(1), RangeError); // This fixture declares min == max.
const decoder = new TextDecoder('utf-8', { fatal: true });
function rawCall(request) {
  const ptr = lazer_alloc(request.length);
  assert(ptr >= 0 && ptr <= memory.buffer.byteLength - request.length);
  new Uint8Array(memory.buffer, ptr, request.length).set(request);
  const out = lazer_call(ptr, request.length);
  const len = lazer_result_len();
  assert(len > 0 && len <= maxPayload);
  assert(out >= 0 && out <= memory.buffer.byteLength - len);
  return JSON.parse(decoder.decode(new Uint8Array(memory.buffer, out, len)));
}
function call(operation, args = {}) {
  return rawCall(Buffer.from(JSON.stringify({ operation, args })));
}
const search = (query, page) => call('search', { platform: 'wasmdemo', query, ...page });

assert.equal(manifest.id, 'example.wasm.catalog');
assert.deepEqual(call('describe'), { providers: [{
  id: manifest.provider, name: manifest.name, auth: [], capabilities: ['search'],
}] });
assert.equal(call('session'), null);
assert.equal(call('logout'), true);
const [harbor, orbit] = search('').songs;
assert.equal(harbor.title, 'Harbor Lights');
assert.equal(orbit.title, 'Quiet Orbit');
assert.deepEqual(search('  HaRbOr ').songs, [harbor]);
assert.deepEqual(search('orbit').songs, [orbit]);
assert.deepEqual(search('no such song'), { songs: [], albums: [], artists: [], playlists: [] });
assert.deepEqual(search('pocket', { limit: 1, offset: 1 }).songs, [orbit]);
assert.deepEqual(search('', { limit: 0 }).songs, []);
assert.deepEqual(rawCall(Buffer.from(String.raw`{ "args": {"query":"\u6e2f\u6e7e"}, "operation":"search" }`)).songs, [harbor]);
assert.deepEqual(search('"orbit"').songs, []);
assert.deepEqual(call('song', { id: 'harbor' }), harbor);
assert.deepEqual(call('song', { id: 'orbit' }), orbit);
assert.equal(call('song', { id: 'missing' }).error.code, 404);
assert.equal(call('stream', { id: 'missing' }).error.code, 404);
assert.equal(call('unknown').error.code, 400);
const wavs = [harbor, orbit].map(song => {
  const stream = call('stream', { id: song.id });
  assert.match(stream.url, /^data:audio\/wav;base64,/);
  const wav = Buffer.from(stream.url.split(',')[1], 'base64');
  assert.equal(stream.contentType, 'audio/wav');
  assert.equal(stream.suffix, 'wav');
  assert.equal(stream.size, wav.length);
  assert.equal(wav.toString('ascii', 0, 4), 'RIFF');
  assert.equal(wav.toString('ascii', 8, 12), 'WAVE');
  assert.equal(wav.toString('ascii', 36, 40), 'data');
  assert.equal(wav.readUInt32LE(4), wav.length - 8);
  assert.equal(wav.readUInt32LE(40), wav.length - 44);
  assert.equal(wav.readUInt32LE(24), 8000);
  assert.equal(wav.readUInt16LE(22), 1);
  assert.equal(wav.readUInt16LE(34), 8);
  assert.equal(stream.bitRate, wav.readUInt32LE(28) * 8);
  assert.equal(song.durationMs, (wav.length - 44) * 1000 / wav.readUInt32LE(28));
  return wav;
});
assert(!wavs[0].equals(wavs[1]));
for (const invalid of ['not JSON', '[]', '{"operation":"search"}',
  '{"args":[],"operation":"search"}', '{"args":{},"operation":"search"} garbage',
  '{"args":{},"operation":[115,101,115,115,105,111,110]}',
  '{"args":{"query":[111,114,98,105,116]},"operation":"search"}',
  '{"args":{"limit":"1"},"operation":"search"}']) {
  assert.equal(rawCall(Buffer.from(invalid)).error.code, 400);
}
assert.equal(rawCall(Uint8Array.of(0xff)).error.code, 400);
const valid = Buffer.from('{"operation":"session","args":{}}');
assert.equal(rawCall(Buffer.concat([valid, Buffer.alloc(maxPayload - valid.length, 32)])), null);
assert.equal(lazer_alloc(-1), -1);
assert.equal(lazer_alloc(maxPayload + 1), -1);
assert.equal(lazer_call(lazer_alloc(8), 9), -1);
assert.equal(lazer_result_len(), 0);
console.log(`Verified ${manifest.id}: ${bytes.length} B, zero imports, 16 fixed pages, two searchable songs and distinct valid WAV previews.`);
