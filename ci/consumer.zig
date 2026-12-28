//! What a project that depends on morse writes.
const std = @import("std");
const morse = @import("morse");

pub fn main() !void {
    var buffer: [256]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try morse.cursorTo(&writer, .{ .row = 1, .col = 1 });
    try morse.setStyle(&writer, .{ .fg = try morse.Color.parse("#ff8800") });

    const save = try morse.Shortcut.parse("ctrl+s");
    std.debug.assert(morse.KeyEvent.typed("s", .{ .ctrl = true }).matches(save.key, save.mods));

    var sequence: [128]u8 = undefined;
    var outside: morse.Passthrough = .init(&writer, &.{.tmux}, &sequence);
    try morse.notice.show(&outside.writer, .{ .id = "build", .title = "Built" });
    try outside.writer.flush();
}
