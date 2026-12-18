// labelle-gamepad: the browser side of the web source (src/sources/web.zig,
// labelle-toolkit/labelle-gamepad#55).
//
// An Emscripten --js-library. `plugin.labelle` declares it as
// `.web_js.library`, and labelle-web adds it to the game's emcc link. The Zig
// source calls these functions as `extern`s. Every symbol is prefixed with
// `labelle_gamepad_`, because all plugins share one library namespace.
//
// The Zig side owns all game state. This file only answers three questions
// per gamepad index: is a pad there (and with which layout), what are its
// button and axis values, and what is its id string.

addToLibrary({
  // Per-index counts of gamepadconnected/gamepaddisconnected events since the
  // last take_edges call. A pad unplugged and plugged back between two
  // frames reads present both times; the count tells the two apart.
  $labelleGamepadEdges: [],
  $labelleGamepadListening: false,

  $labelleGamepadGet__deps: [],
  $labelleGamepadGet: (index) => {
    if (typeof navigator === 'undefined' || !navigator.getGamepads) return null;
    let pads;
    try {
      pads = navigator.getGamepads();
    } catch (e) {
      // A Permissions-Policy that blocks "gamepad" throws.
      return null;
    }
    if (!pads) return null;
    // Look the pad up by its own index: some browsers return a dense list.
    for (let i = 0; i < pads.length; i++) {
      const p = pads[i];
      if (p && p.index === index) return p.connected === false ? null : p;
    }
    return null;
  },

  // `__sig`: i = i32, p = pointer, v = void. With `p`, Emscripten hands a
  // pointer over unsigned, so a heap past 2 GB still addresses correctly.
  labelle_gamepad_web_init__sig: 'v',
  labelle_gamepad_web_init__deps: ['$labelleGamepadEdges', '$labelleGamepadListening'],
  labelle_gamepad_web_init: () => {
    if (labelleGamepadListening) return;
    labelleGamepadListening = true;
    if (typeof window === 'undefined' || !window.addEventListener) return;
    const count = (e) => {
      const i = e && e.gamepad ? e.gamepad.index : -1;
      if (i >= 0) labelleGamepadEdges[i] = (labelleGamepadEdges[i] || 0) + 1;
    };
    window.addEventListener('gamepadconnected', count);
    window.addEventListener('gamepaddisconnected', count);
  },

  // Fill out[0..len) as floats: the standard layout's button values, then its
  // axes. Returns 0 when no pad is at `index`, 1 for a pad with
  // `mapping === "standard"`, 2 for one with no known layout.
  labelle_gamepad_web_sample__sig: 'iipi',
  labelle_gamepad_web_sample__deps: ['$labelleGamepadGet'],
  labelle_gamepad_web_sample: (index, out, len) => {
    const p = labelleGamepadGet(index);
    if (!p) return 0;
    const base = out >>> 2; // unsigned: a pointer past 2 GB stays positive
    const buttons = p.buttons || [];
    const axes = p.axes || [];
    const nb = Math.min(buttons.length, 17);
    for (let i = 0; i < len; i++) HEAPF32[base + i] = 0;
    for (let i = 0; i < nb && i < len; i++) {
      const b = buttons[i];
      let v = typeof b === 'number' ? b : (b && typeof b.value === 'number' ? b.value : 0);
      // A digital button some browsers report as pressed with value 0. The
      // analog triggers (6, 7) keep their level.
      if (b && b.pressed && v < 0.5 && i !== 6 && i !== 7) v = 1;
      HEAPF32[base + i] = v;
    }
    for (let i = 0; i < 4 && 17 + i < len; i++) {
      HEAPF32[base + 17 + i] = typeof axes[i] === 'number' ? axes[i] : 0;
    }
    return p.mapping === 'standard' ? 1 : 2;
  },

  labelle_gamepad_web_take_edges__sig: 'ii',
  labelle_gamepad_web_take_edges__deps: ['$labelleGamepadEdges'],
  labelle_gamepad_web_take_edges: (index) => {
    const n = labelleGamepadEdges[index] || 0;
    labelleGamepadEdges[index] = 0;
    return n;
  },

  // Write Gamepad.id as UTF-8 into buf (at most cap - 1 bytes and a NUL) and
  // return the byte count before the NUL.
  labelle_gamepad_web_id__sig: 'iipi',
  labelle_gamepad_web_id__deps: ['$labelleGamepadGet', '$stringToUTF8'],
  labelle_gamepad_web_id: (index, buf, cap) => {
    const p = labelleGamepadGet(index);
    if (!p || cap <= 0) return 0;
    return stringToUTF8(String(p.id || ''), buf, cap);
  },
});
