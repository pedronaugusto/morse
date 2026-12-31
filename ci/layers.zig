//! Production source layers, lowest first. Every production source has one
//! place; test code is in no layer.
const gantry = @import("gantry");

pub const layers: []const gantry.rules.Layer = &.{
    .{ .name = "values", .patterns = &.{
        "src/base64.zig",
        "src/utf8.zig",
        "src/framing.zig",
        "src/key/event.zig",
        "src/seq.zig",
        "src/strings.zig",
        "src/strip.zig",
        "src/text.zig",
        "src/metadata.zig",
        "src/key/shortcut.zig",
    } },
    .{ .name = "sequences", .patterns = &.{
        "src/clipboard.zig",
        "src/cursor.zig",
        "src/graphics.zig",
        "src/iterm.zig",
        "src/mode.zig",
        "src/mouse.zig",
        "src/notice.zig",
        "src/notify.zig",
        "src/osc.zig",
        "src/passthrough.zig",
        "src/program_status.zig",
        "src/query.zig",
        "src/sixel.zig",
        "src/status.zig",
        "src/style.zig",
        "src/tcap.zig",
        "src/typed_clipboard.zig",
    } },
    .{ .name = "protocols", .patterns = &.{
        "src/device.zig",
        "src/key/encode.zig",
        "src/multicursor.zig",
        "src/win32.zig",
    } },
    .{ .name = "replies", .patterns = &.{
        "src/reply.zig",
    } },
    .{ .name = "stream", .patterns = &.{
        "src/key.zig",
    } },
    .{ .name = "probes", .patterns = &.{
        "src/probe.zig",
    } },
    .{ .name = "public", .patterns = &.{
        "src/morse.zig",
    } },
};

pub const entries: []const []const u8 = &.{};

pub const modules: []const gantry.NamedModule = &.{
    .{ .name = "morse", .path = "src/morse.zig", .from = "src/testing/literal_rejected.zig" },
};
pub const references: []const gantry.rules.ReferenceRule = &.{
    .{ .name = "named dependencies", .unresolved_only = true, .except_targets = &.{
        "aegis",
        "rejection_options",
        "shakedown",
        "std",
    } },
    .{ .name = "source siblings", .suffix = ".zig", .relative = true, .except_targets = &.{"src/**"} },
};

pub const required = [_][]const u8{
    "src/base64.zig",
    "src/utf8.zig",
    "src/framing.zig",
    "src/key/event.zig",
    "src/seq.zig",
    "src/strings.zig",
    "src/strip.zig",
    "src/text.zig",
    "src/metadata.zig",
    "src/key/shortcut.zig",
    "src/clipboard.zig",
    "src/cursor.zig",
    "src/graphics.zig",
    "src/iterm.zig",
    "src/mode.zig",
    "src/mouse.zig",
    "src/notice.zig",
    "src/notify.zig",
    "src/osc.zig",
    "src/passthrough.zig",
    "src/query.zig",
    "src/sixel.zig",
    "src/status.zig",
    "src/style.zig",
    "src/tcap.zig",
    "src/typed_clipboard.zig",
    "src/device.zig",
    "src/key/encode.zig",
    "src/multicursor.zig",
    "src/win32.zig",
    "src/reply.zig",
    "src/key.zig",
    "src/probe.zig",
    "src/morse.zig",
    "src/tests.zig",
};

/// Tokens only their owners may spell. morse spells and reads bytes; the
/// terminal device, its modes and the console are conduit's. Library code
/// and unit tests leave clocks to the caller and `bench/`.
pub const owned: []const gantry.rules.TokenRule = &.{
    .{ .name = "console owner", .tokens = &.{ "CreateFileW", "ReadConsoleInputW", "GetConsoleMode", "SetConsoleMode" } },
    .{ .name = "console owner", .kind = .string, .tokens = &.{"kernel32"} },
    .{ .name = "terminal mode owner", .tokens = &.{ "tcgetattr", "tcsetattr", "ioctl" } },
    .{ .name = "clocks belong to the caller", .tokens = &.{
        "Clock",          "Timer",              "Instant",                 "nanoTimestamp",
        "microTimestamp", "milliTimestamp",     "timestamp",               "clock_gettime",
        "gettimeofday",   "mach_absolute_time", "QueryPerformanceCounter", "sleep",
    } },
};
