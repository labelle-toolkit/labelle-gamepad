// Tests for web/gamepad.lib.js, the web source's Emscripten --js-library
// (labelle-toolkit/labelle-gamepad#55). Run with `node --test 'tests/web/*.mjs'`
// (quoted: Node expands the glob itself; a bare directory fails on Node 22).
//
// The library is evaluated in a vm context that stands in for the Emscripten
// runtime: `addToLibrary` captures the entries, `$name` entries become
// globals (as Emscripten emits them), and HEAPF32/HEAPU8/stringToUTF8 sit on a
// small fake heap. `navigator.getGamepads` and the window events are fakes.

import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import vm from 'node:vm';

const libPath = fileURLToPath(new URL('../../web/gamepad.lib.js', import.meta.url));
const libSource = readFileSync(libPath, 'utf8');

function load({ pads = [], getGamepads } = {}) {
  const heap = new ArrayBuffer(4096);
  const listeners = {};
  const ctx = {
    HEAPF32: new Float32Array(heap),
    HEAPU8: new Uint8Array(heap),
    navigator: { getGamepads: getGamepads || (() => pads) },
    window: {
      addEventListener: (type, fn) => {
        (listeners[type] ||= []).push(fn);
      },
    },
    stringToUTF8: (str, ptr, max) => {
      const bytes = new TextEncoder().encode(str);
      const n = Math.min(bytes.length, max - 1);
      ctx.HEAPU8.set(bytes.subarray(0, n), ptr);
      ctx.HEAPU8[ptr + n] = 0;
      return n;
    },
  };
  let lib = null;
  ctx.addToLibrary = (entries) => {
    lib = entries;
  };
  vm.createContext(ctx);
  vm.runInContext(libSource, ctx, { filename: libPath });
  assert.ok(lib, 'the file calls addToLibrary');
  for (const [key, value] of Object.entries(lib)) {
    if (key.endsWith('__deps') || key.endsWith('__sig')) continue;
    if (key.startsWith('$')) {
      // Emscripten emits `$name: value` as a global `name`; arrays and
      // objects are fresh per build.
      ctx[key.slice(1)] = Array.isArray(value) ? [] : value;
    }
  }
  const call = (name, ...args) => {
    assert.equal(typeof lib[name], 'function', `${name} is a library function`);
    return lib[name](...args);
  };
  const fire = (type, gamepad) => (listeners[type] || []).forEach((fn) => fn({ gamepad }));
  return { lib, ctx, call, fire, listeners };
}

function pad({ index = 0, mapping = 'standard', id = 'pad', buttons = [], axes = [0, 0, 0, 0] } = {}) {
  const b = Array.from({ length: 17 }, (_, i) => buttons[i] || { pressed: false, value: 0 });
  return { index, mapping, id, connected: true, buttons: b, axes };
}

test('every exported function is prefixed labelle_gamepad_', () => {
  const { lib } = load();
  for (const key of Object.keys(lib)) {
    if (key.startsWith('$')) assert.match(key, /^\$labelleGamepad/);
    else assert.match(key, /^labelle_gamepad_web_/);
  }
});

test('every library function declares a __sig with unsigned pointers', () => {
  const { lib } = load();
  const want = {
    labelle_gamepad_web_init: 'v',
    labelle_gamepad_web_sample: 'iipi',
    labelle_gamepad_web_take_edges: 'ii',
    labelle_gamepad_web_id: 'iipi',
  };
  for (const [name, sig] of Object.entries(want)) assert.equal(lib[`${name}__sig`], sig, name);
});

test('sample: a pointer past 2 GB (negative as i32) still indexes forward', () => {
  // Emscripten hands a `p` argument over unsigned; `>>>` keeps it so.
  const p = pad({ buttons: [{ pressed: true, value: 1 }] });
  const { call, ctx } = load({ pads: [p] });
  const heap = new Float32Array(32);
  ctx.HEAPF32 = new Proxy(heap, {
    set(target, key, v) {
      const i = Number(key);
      if (Number.isInteger(i)) {
        assert.ok(i >= 0, `index ${i} is unsigned`);
        target[i % 32] = v;
        return true;
      }
      target[key] = v;
      return true;
    },
  });
  assert.equal(call('labelle_gamepad_web_sample', 0, 0x80000000, 21), 1);
});

test('sample: no pad at the index reads 0 and writes nothing', () => {
  const { call, ctx } = load({ pads: [null, null, null, null] });
  ctx.HEAPF32.fill(7);
  assert.equal(call('labelle_gamepad_web_sample', 0, 0, 21), 0);
  assert.equal(ctx.HEAPF32[0], 7);
});

test('sample: a standard pad writes button values then axes', () => {
  const buttons = [];
  buttons[0] = { pressed: true, value: 1 };
  buttons[7] = { pressed: true, value: 0.25 }; // analog trigger keeps its level
  buttons[12] = { pressed: true, value: 0 }; // pressed digital with value 0
  const p = pad({ index: 1, buttons, axes: [0.5, -1, 0, 1] });
  const { call, ctx } = load({ pads: [null, p] });
  const out = 64; // byte offset in the heap
  assert.equal(call('labelle_gamepad_web_sample', 1, out, 21), 1);
  const f = ctx.HEAPF32.subarray(out >> 2, (out >> 2) + 21);
  assert.equal(f[0], 1);
  assert.equal(f[7], 0.25);
  assert.equal(f[12], 1);
  assert.equal(f[1], 0);
  assert.deepEqual(Array.from(f.subarray(17, 21)), [0.5, -1, 0, 1]);
});

test('sample: a pad with no known layout reads 2', () => {
  const { call } = load({ pads: [pad({ mapping: '' })] });
  assert.equal(call('labelle_gamepad_web_sample', 0, 0, 21), 2);
});

test('sample: the pad is found by its own index, not its position', () => {
  // Some browsers return a dense list.
  const { call } = load({ pads: [pad({ index: 3 })] });
  assert.equal(call('labelle_gamepad_web_sample', 0, 0, 21), 0);
  assert.equal(call('labelle_gamepad_web_sample', 3, 0, 21), 1);
});

test('sample: a disconnected entry and a throwing getGamepads read as absent', () => {
  const gone = { ...pad(), connected: false };
  assert.equal(load({ pads: [gone] }).call('labelle_gamepad_web_sample', 0, 0, 21), 0);
  const blocked = load({
    getGamepads: () => {
      throw new Error('blocked by Permissions-Policy');
    },
  });
  assert.equal(blocked.call('labelle_gamepad_web_sample', 0, 0, 21), 0);
});

test('init listens for hotplug events once; take_edges counts and resets', () => {
  const { call, fire, listeners } = load();
  call('labelle_gamepad_web_init');
  call('labelle_gamepad_web_init');
  assert.equal(listeners.gamepadconnected.length, 1);
  assert.equal(listeners.gamepaddisconnected.length, 1);
  fire('gamepaddisconnected', { index: 2 });
  fire('gamepadconnected', { index: 2 });
  assert.equal(call('labelle_gamepad_web_take_edges', 2), 2);
  assert.equal(call('labelle_gamepad_web_take_edges', 2), 0);
  assert.equal(call('labelle_gamepad_web_take_edges', 0), 0);
});

test('id: writes Gamepad.id as NUL-terminated UTF-8, bounded by cap', () => {
  const { call, ctx } = load({ pads: [pad({ id: 'Xbox 360 Controller (XInput STANDARD GAMEPAD)' })] });
  const n = call('labelle_gamepad_web_id', 0, 128, 64);
  const text = new TextDecoder().decode(ctx.HEAPU8.subarray(128, 128 + n));
  assert.equal(text, 'Xbox 360 Controller (XInput STANDARD GAMEPAD)');
  assert.equal(ctx.HEAPU8[128 + n], 0);
  assert.equal(call('labelle_gamepad_web_id', 0, 256, 5), 4);
  assert.equal(call('labelle_gamepad_web_id', 1, 256, 64), 0); // no pad
});
