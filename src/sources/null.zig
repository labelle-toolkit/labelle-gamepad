//! The null source: no devices, no events, every query reads idle.
//!
//! Selected when the project sets `.source = .none`, and by `.auto` on
//! every target that has no native source yet. It is complete, not a TODO
//! stub: a game that declares the plugin on such a target builds and runs,
//! it just never sees a controller.

const types = @import("../types.zig");

pub const name = "none";

pub fn init() void {}

pub fn deinit() void {}

pub fn pollEvents(out: []types.GamepadEvent) usize {
    _ = out;
    return 0;
}

pub fn describe(out: []types.GamepadDescription) usize {
    _ = out;
    return 0;
}

pub fn update() void {}

pub fn isAvailable(slot: u32) bool {
    _ = slot;
    return false;
}

pub fn isButtonDown(slot: u32, button: u32) bool {
    _ = slot;
    _ = button;
    return false;
}

pub fn isButtonPressed(slot: u32, button: u32) bool {
    _ = slot;
    _ = button;
    return false;
}

pub fn axisValue(slot: u32, axis: u32) f32 {
    _ = slot;
    _ = axis;
    return 0;
}
