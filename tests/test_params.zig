//! `plugin_params` for the API tests: the defaults, except `.source = .none`.
//! The black-box tests check the API shape and the driver wiring, so they
//! must not depend on what hardware the host has plugged in. The native
//! sources are covered by their own pure tests (src/) and by the runtime
//! harness (tools/run_detection_check.sh on Linux).

pub const Source = enum { auto, none, evdev, xinput, apple_gc, sdl2, android, web };
pub const source: Source = .none;
pub const hidapi: bool = false;
pub const max_players: i64 = 8;
