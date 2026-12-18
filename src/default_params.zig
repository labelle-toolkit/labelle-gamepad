//! Default `plugin_params` for a standalone build of this package
//! (`zig build test`, or a game that wires the module by hand).
//!
//! In a labelle game the assembler replaces this module: it renders the
//! project's `.params` (validated against `.params_schema` in
//! `plugin.labelle`) into `plugin_gamepad_params.zig` and injects it under
//! the same `plugin_params` import name. Keep these values, and the enum
//! vocabulary, in sync with `plugin.labelle`.

pub const Source = enum { auto, none, evdev, xinput, apple_gc, sdl2, android, web };
pub const source: Source = .auto;
pub const hidapi: bool = false;
pub const max_players: i64 = 8;
