'use strict';

// The owner validates the binary ABI/declared limits before transferring its
// private copy. Compilation, instantiation (including start), and every guest
// function run here so Worker.terminate() also interrupts a busy guest.
const maxModuleBytes = 2 * 1024 * 1024;
const maxMemoryBytes = 256 * 65536;
const maxMessageBytes = 256 * 1024;
const utf8 = new TextDecoder('utf-8', { fatal: true });
const encoder = new TextEncoder();
let instance;
let guest;
let callExport;
let hostCallEnabled = false;
const pendingHost = new Map();
let nextHost = 0;

function nonnegativeI32(value, name) {
  if (!Number.isInteger(value) || value < 0 || value > 0x7fffffff) {
    throw new Error(`${name} did not return a nonnegative i32.`);
  }
  return value;
}

function view(pointer, length) {
  // Any guest function, including result_len, can grow and detach old memory.
  const buffer = guest.memory.buffer;
  if (!(buffer instanceof ArrayBuffer) || buffer.byteLength > maxMemoryBytes ||
      pointer > buffer.byteLength || length > buffer.byteLength - pointer) {
    throw new Error('WebAssembly buffer lies outside plugin memory.');
  }
  return new Uint8Array(buffer, pointer, length);
}

function instantiate(bytes) {
  if (instance || bytes.byteLength === 0 || bytes.byteLength > maxModuleBytes) {
    throw new Error('Invalid WebAssembly module size or duplicate start.');
  }
  const module = new WebAssembly.Module(bytes);
  const imports = WebAssembly.Module.imports(module);
  if (imports.length > 0) {
    if (!(imports.length === 1 &&
          imports[0].module === 'lazer' && imports[0].name === 'host_call' &&
          imports[0].kind === 'function')) {
      throw new Error('WebAssembly plugin imports are restricted to lazer.host_call.');
    }
    if (typeof WebAssembly.Suspending !== 'function' ||
        typeof WebAssembly.promising !== 'function') {
      throw new Error('This browser cannot suspend a WebAssembly module for host calls (JSPI is unavailable).');
    }
    hostCallEnabled = true;
  }
  let importObject = Object.create(null);
  if (hostCallEnabled) {
    importObject = {
      lazer: {
        host_call: new WebAssembly.Suspending((opPtr, opLen, argsPtr, argsLen, outPtr, outCapacity) => {
          const operation = utf8.decode(view(opPtr, opLen));
          const args = utf8.decode(view(argsPtr, argsLen));
          const id = ++nextHost;
          self.postMessage(['host', id, operation, args]);
          return new Promise((resolve) => {
            pendingHost.set(id, (payload) => {
              const reply = new Uint8Array(payload);
              if (reply.byteLength > outCapacity) {
                resolve(-1);
                return;
              }
              view(outPtr, reply.byteLength).set(reply);
              resolve(reply.byteLength);
            });
          });
        }),
      },
    };
  }
  instance = new WebAssembly.Instance(module, importObject);
  guest = instance.exports;
  if (!(guest.memory instanceof WebAssembly.Memory) ||
      Object.values(guest).filter(value => value instanceof WebAssembly.Memory).length !== 1) {
    throw new Error('Expected exactly one exported WebAssembly memory.');
  }
  for (const [name, arity] of [['lazer_alloc', 1], ['lazer_call', 2], ['lazer_result_len', 0]]) {
    if (typeof guest[name] !== 'function' || guest[name].length !== arity) {
      throw new Error(`Invalid WebAssembly function: ${name}.`);
    }
  }
  callExport = hostCallEnabled
      ? WebAssembly.promising(guest.lazer_call)
      : guest.lazer_call;
}

async function call(request) {
  if (!guest || request.byteLength > maxMessageBytes) throw new Error('Invalid WebAssembly request.');
  utf8.decode(request);
  const input = nonnegativeI32(guest.lazer_alloc(request.byteLength), 'lazer_alloc');
  view(input, request.byteLength).set(request);
  const output = nonnegativeI32(await callExport(input, request.byteLength), 'lazer_call');
  const length = nonnegativeI32(guest.lazer_result_len(), 'lazer_result_len');
  if (length === 0 || length > maxMessageBytes) throw new Error('Invalid WebAssembly result length.');
  const result = view(output, length);
  utf8.decode(result);
  return result.slice().buffer;
}

self.onmessage = async ({ data }) => {
  try {
    if (Array.isArray(data) && data[0] === 'hostResult' && data.length === 4) {
      const settle = pendingHost.get(data[1]);
      if (settle) {
        pendingHost.delete(data[1]);
        if (data[2] === true) settle(data[3]);
        else throw new Error(String(data[3] || 'host call failed'));
      }
      return;
    }
    if (!Array.isArray(data) || data.length !== 2 || !(data[1] instanceof ArrayBuffer)) {
      throw new Error('Invalid WebAssembly worker request.');
    }
    const [operation, buffer] = data;
    const bytes = new Uint8Array(buffer);
    if (operation === 'start') {
      instantiate(bytes);
      self.postMessage(null);
    } else if (operation === 'call') {
      const result = await call(bytes);
      self.postMessage(result, [result]);
    } else {
      throw new Error('Unknown WebAssembly worker operation.');
    }
  } catch (error) {
    self.postMessage(String(error.message || error).slice(0, 256));
    self.close();
  }
};
