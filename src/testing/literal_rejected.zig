//! Compile-error fixtures: text known at compile time that is no colour and
//! no shortcut. What each case is refused with is in build.zig.
const morse = @import("morse");
const options = @import("rejection_options");

export fn rejected() u8 {
    return switch (options.case) {
        0 => morse.Color.literal("mauve").r,
        1 => morse.Shortcut.literal("ctl+c").mods.bits(),
        else => unreachable,
    };
}
