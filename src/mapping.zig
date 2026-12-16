//! Canonical button/axis numbering and the name-only vendor classifier.
//!
//! Every source reports state in ONE numbering, the engine's fixed ABI
//! (`types.Button` / `types.Axis`): sticks in [-1, 1], triggers in [0, 1],
//! and an analog trigger past `TRIGGER_BUTTON_THRESHOLD` also reads as its
//! digital `*_trigger_2` button. Sources speak `u32` codes so they stay
//! independent of the enum types; the API converts with `buttonCode` /
//! `axisCode`.
//!
//! `typeHintFromName` is copied from labelle-core `src/gamepad.zig`.

const std = @import("std");
const types = @import("types.zig");

const Button = types.Button;
const Axis = types.Axis;
const TypeHint = types.TypeHint;

/// Highest canonical button code (`Button.right_thumb`).
pub const MAX_CANONICAL_BUTTON: u32 = blk: {
    var max: u32 = 0;
    for (std.enums.values(Button)) |b| max = @max(max, @backingInt(b));
    break :blk max;
};

/// Number of canonical axes.
pub const AXIS_COUNT: usize = std.enums.values(Axis).len;

/// Trigger-axis level (normalized 0..1) at or above which the synthesized
/// analog-trigger button reads pressed.
pub const TRIGGER_BUTTON_THRESHOLD: f32 = 0.5;

/// The canonical `u32` code a source understands for `button`.
pub inline fn buttonCode(button: Button) u32 {
    return @backingInt(button);
}

/// The canonical `u32` code a source understands for `axis`.
pub inline fn axisCode(axis: Axis) u32 {
    return @backingInt(axis);
}

/// Best-guess vendor family from a human-readable device name string.
///
/// Shared name→type classifier for any source that only has a name to go on
/// (Android `InputDevice.getName()`, the SDL controller name, the WebGamepad
/// `id` string). Sources with a stable USB vendor id (Linux evdev, Apple GC
/// profile) should classify from that instead — this is the name-only path.
///
/// Matching is case-insensitive substring. A non-empty name that matches no
/// known family is `.generic`; an empty name is `.unknown`.
pub fn typeHintFromName(name: []const u8) TypeHint {
    if (containsIgnoreCase(name, "xbox") or
        containsIgnoreCase(name, "microsoft")) return .xbox;
    // Nintendo BEFORE the PlayStation block: the latter treats the generic
    // "wireless controller" as PlayStation, but Nintendo pads commonly report
    // names like "Nintendo Switch Wireless Controller" — match the specific
    // brand keywords first so they don't fall into the generic PS bucket.
    if (containsIgnoreCase(name, "nintendo") or
        containsIgnoreCase(name, "switch") or
        containsIgnoreCase(name, "joy-con") or
        containsIgnoreCase(name, "pro controller")) return .nintendo;
    if (containsIgnoreCase(name, "playstation") or
        containsIgnoreCase(name, "dualsense") or
        containsIgnoreCase(name, "dualshock") or
        containsIgnoreCase(name, "sony") or
        containsIgnoreCase(name, "wireless controller")) return .playstation;
    if (name.len > 0) return .generic;
    return .unknown;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    return std.ascii.findIgnoreCase(haystack, needle) != null;
}

test "canonical numbering matches the engine ABI" {
    // The engine's GamepadButton / GamepadAxis values (labelle-engine
    // src/input_types.zig). A game that stored raw codes keeps working.
    try std.testing.expectEqual(@as(u32, 0), buttonCode(.unknown));
    try std.testing.expectEqual(@as(u32, 1), buttonCode(.left_face_up));
    try std.testing.expectEqual(@as(u32, 7), buttonCode(.right_face_down));
    try std.testing.expectEqual(@as(u32, 12), buttonCode(.right_trigger_2));
    try std.testing.expectEqual(@as(u32, 15), buttonCode(.middle_right));
    try std.testing.expectEqual(@as(u32, 17), buttonCode(.right_thumb));
    try std.testing.expectEqual(@as(u32, 17), MAX_CANONICAL_BUTTON);
    try std.testing.expectEqual(@as(u32, 0), axisCode(.left_x));
    try std.testing.expectEqual(@as(u32, 5), axisCode(.right_trigger));
    try std.testing.expectEqual(@as(usize, 6), AXIS_COUNT);
}

test "typeHintFromName classifies known vendor families (name-only path)" {
    try std.testing.expectEqual(TypeHint.xbox, typeHintFromName("Xbox Wireless Controller"));
    try std.testing.expectEqual(TypeHint.xbox, typeHintFromName("XBOX 360 For Windows"));
    try std.testing.expectEqual(TypeHint.xbox, typeHintFromName("Microsoft X-Box pad"));
    try std.testing.expectEqual(TypeHint.playstation, typeHintFromName("Sony DualSense Wireless Controller"));
    try std.testing.expectEqual(TypeHint.playstation, typeHintFromName("PLAYSTATION(R)3 Controller"));
    try std.testing.expectEqual(TypeHint.playstation, typeHintFromName("Wireless Controller"));
    try std.testing.expectEqual(TypeHint.nintendo, typeHintFromName("Nintendo Switch Pro Controller"));
    try std.testing.expectEqual(TypeHint.nintendo, typeHintFromName("Joy-Con (L)"));
    // Nintendo brand keywords must win over the generic "wireless controller"
    // PlayStation fallback (regression: this used to classify as playstation).
    try std.testing.expectEqual(TypeHint.nintendo, typeHintFromName("Nintendo Switch Wireless Controller"));
    try std.testing.expectEqual(TypeHint.generic, typeHintFromName("Generic USB Joystick"));
    try std.testing.expectEqual(TypeHint.unknown, typeHintFromName(""));
}
