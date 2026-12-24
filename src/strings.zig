//! Text carried inside terminal control strings.
//!
//! A control in it is any C0 control (0x00-0x1f), DEL (0x7f) or C1 control
//! (U+0080-U+009F). A C1 control counts in both forms a terminal may read it
//! in, UTF-8 and a lone byte 0x80-0x9f that is no part of a codepoint: some
//! terminals end a string at the one that is `ST`, or begin a sequence at
//! the one that is `CSI`. Text is read as whole: a codepoint its end cuts is
//! none, since what a writer puts behind it does not finish it.
const std = @import("std");
const utf8 = @import("utf8.zig");

const Writer = std.Io.Writer;

/// A string writer can fail to write, or refuse unsafe caller text.
pub const TextError = Writer.Error || error{ControlInText};

/// `checkText` found a C0 control, DEL or a C1 control.
pub const CheckTextError = error{ControlInText};

/// `printable`'s `out` is too short for the text it keeps.
pub const PrintableError = error{NoSpaceLeft};

/// Refuses C0 controls (0x00–0x1f), DEL (0x7f) and C1 controls
/// (U+0080–U+009F, and a lone byte 0x80–0x9f that is no part of a
/// codepoint, such as one of a codepoint the end of `text` cuts). No text is
/// edited.
pub fn checkText(text: []const u8) CheckTextError!void {
    if (hasControl(text)) return error.ControlInText;
}

/// Writes `parts` in order, refusing what `checkText` refuses in each part
/// `checked` marks; nothing is written when one is refused.
///
/// When the writer's buffer has room for all of it, each part is copied in
/// once and a checked part is read for controls as it is copied, so the text
/// is read once; the bytes only become written when every checked part is
/// clean, and a refusal leaves the buffer's contents as they were. Without
/// that room the checked parts are read first and everything is then handed
/// to the writer together.
pub inline fn writeChecked(comptime checked: []const bool, w: *Writer, parts: [checked.len][]const u8) TextError!void {
    var total: usize = 0;
    inline for (parts) |part| total += part.len;
    if (w.unusedCapacityLen() >= total) {
        const dest = w.unusedCapacitySlice();
        var at: usize = 0;
        var refused = false;
        inline for (parts, checked) |part, check| {
            if (check) {
                refused = copyControl(dest[at..][0..part.len], part) or refused;
            } else {
                @memcpy(dest[at..][0..part.len], part);
            }
            at += part.len;
        }
        if (refused) return error.ControlInText;
        w.advance(total);
        return;
    }
    inline for (parts, checked) |part, check| if (check) try checkText(part);
    var all = parts;
    try w.writeVecAll(&all);
}

/// Copies `text` into `dest`, which is as long, and says whether it held a
/// control: `hasControl` with a store after each load.
fn copyControl(dest: []u8, text: []const u8) bool {
    return scan(true, dest, text);
}

/// Whether `text` holds a C0 control, DEL or a C1 control.
///
/// Text that reaches a writer is almost always clean, so the whole string is
/// read before the answer is asked for: a vector at a time, the compares of
/// every block folded into one set of lanes and reduced once at the end. The
/// last block overlaps the one before it rather than finishing a byte at a
/// time. Text shorter than one vector is read a byte at a time.
///
/// A byte in 0x80-0x9f is a C1 control or part of a codepoint, which takes
/// the bytes around it to tell: text holding one is read again, a codepoint
/// at a time.
pub fn hasControl(text: []const u8) bool {
    return scan(false, &.{}, text);
}

/// A C0 control or DEL.
fn isControl(b: u8) bool {
    return b < 0x20 or b == 0x7f;
}

/// A byte that is a C1 control on its own and may be part of a codepoint.
fn maybeC1(b: u8) bool {
    return b & 0xe0 == 0x80;
}

/// The front of some text: one codepoint, or one byte that is not UTF-8.
const Unit = struct {
    len: usize,
    control: bool,

    /// Reads the one at the front of `text`, which is not empty. The bytes
    /// of a codepoint the end of `text` cuts are bytes that are not UTF-8.
    fn first(text: []const u8) Unit {
        if (text[0] < 0x80) return .{ .len = 1, .control = isControl(text[0]) };
        return switch (utf8.codepoint(text)) {
            .text => |n| .{ .len = n, .control = false },
            .control => |n| .{ .len = n, .control = true },
            .invalid, .partial => .{ .len = 1, .control = maybeC1(text[0]) },
        };
    }
};

/// `hasControl` over `text`, read a codepoint at a time.
fn hasControlUnit(text: []const u8) bool {
    var i: usize = 0;
    while (i < text.len) {
        const unit: Unit = .first(text[i..]);
        if (unit.control) return true;
        i += unit.len;
    }
    return false;
}

/// `hasControl` over `text`, copying it into `dest` as it goes when `copy`.
fn scan(comptime copy: bool, dest: []u8, text: []const u8) bool {
    if (!@inComptime()) {
        if (std.simd.suggestVectorLength(u8)) |block_len| {
            if (text.len >= block_len) return scanBlocks(block_len, copy, dest, text);
        }
    }
    var any = false;
    var c1 = false;
    for (text, 0..) |b, i| {
        if (copy) dest[i] = b;
        any = any or isControl(b);
        c1 = c1 or maybeC1(b);
    }
    return any or (c1 and hasControlUnit(text));
}

/// `scan` over `text`, which is at least `block_len` long.
fn scanBlocks(comptime block_len: usize, comptime copy: bool, dest: []u8, text: []const u8) bool {
    const block_type = @Vector(block_len, u8);
    const space: block_type = @splat(0x20);
    const del: block_type = @splat(0x7f);
    const top: block_type = @splat(0xe0);
    const high: block_type = @splat(0x80);
    var any: @Vector(block_len, bool) = @splat(false);
    var c1: @Vector(block_len, bool) = @splat(false);
    var i: usize = 0;
    while (i + block_len <= text.len) : (i += block_len) {
        const block: block_type = text[i..][0..block_len].*;
        if (copy) dest[i..][0..block_len].* = block;
        any = any | (block < space) | (block == del);
        c1 = c1 | (block & top == high);
    }
    if (i < text.len) {
        // The last block overlaps the one before it, and so does its store:
        // the overlapping bytes are written twice, with the same values.
        const last = text.len - block_len;
        const block: block_type = text[last..][0..block_len].*;
        if (copy) dest[last..][0..block_len].* = block;
        any = any | (block < space) | (block == del);
        c1 = c1 | (block & top == high);
    }
    return @reduce(.Or, any) or (@reduce(.Or, c1) and hasControlUnit(text));
}

/// Explicitly strips what `checkText` refuses into `out`, preserving every
/// other byte, including UTF-8. The returned slice borrows `out`; no
/// allocation.
/// `NoSpaceLeft` is returned before changing `out` when it cannot fit.
/// `out` may be the same buffer as `text`, for stripping in place.
pub fn printable(out: []u8, text: []const u8) PrintableError![]u8 {
    var needed: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const unit: Unit = .first(text[i..]);
        if (!unit.control) needed += unit.len;
        i += unit.len;
    }
    if (out.len < needed) return error.NoSpaceLeft;
    var n: usize = 0;
    i = 0;
    while (i < text.len) {
        // Read before it is written over: in place, `n` never passes `i`.
        const unit: Unit = .first(text[i..]);
        if (!unit.control) {
            std.mem.copyForwards(u8, out[n..][0..unit.len], text[i..][0..unit.len]);
            n += unit.len;
        }
        i += unit.len;
    }
    return out[0..n];
}

test "printable strips controls explicitly and preserves UTF-8, including in place" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("café 🐈", try printable(&buf, "\x00café\x1b 🐈\x07\x7f"));
    var inplace = "a\x1bb\x07c".*;
    try std.testing.expectEqualStrings("abc", try printable(&inplace, &inplace));
    var short = [_]u8{99};
    try std.testing.expectError(error.NoSpaceLeft, printable(&short, "ab"));
    try std.testing.expectEqual(@as(u8, 99), short[0]);
}

test "a C1 control is refused and stripped in both forms, and a codepoint holding its byte is not" {
    var buf: [64]u8 = undefined;
    for (0x80..0xa0) |n| {
        const byte: u8 = @intCast(n);
        for ([_][]const u8{ &.{ 'a', 0xc2, byte, 'b' }, &.{ 'a', byte, 'b' }, &.{ 'a', 0xff, byte, 'b' } }, [_][]const u8{ "ab", "ab", "a\xffb" }) |text, left| {
            try std.testing.expectError(error.ControlInText, checkText(text));
            try std.testing.expectEqualStrings(left, try printable(&buf, text));
        }
        // U+0400 and up, U+4000 and up, U+10000 and up, ending in the byte.
        for ([_][]const u8{ &.{ 0xd0, byte }, &.{ 0xe4, byte, byte }, &.{ 0xf0, 0x90, byte, byte } }) |text| {
            try checkText(text);
            try std.testing.expectEqualStrings(text, try printable(&buf, text));
        }
    }
    // A codepoint the end cuts is none: its bytes stand alone there, whether
    // or not they are the start of one.
    for ([_][]const u8{ "a\xe4\x9b", "a\xe0\x9b", "a\xf0\x9f", "a\xf4\x90", "a\xf5\x9b" }) |text| {
        try std.testing.expectError(error.ControlInText, checkText(text));
        try std.testing.expectEqualStrings(text[0..2], try printable(&buf, text));
    }
    try checkText("a\xe4\xb8");
    try std.testing.expectEqualStrings("a\xe4\xb8", try printable(&buf, "a\xe4\xb8"));
    var inplace = "a\u{9b}\u{431}\x9cc".*;
    try std.testing.expectEqualStrings("a\u{431}c", try printable(&inplace, &inplace));
}

test "checkText reads a codepoint whole wherever it falls" {
    var buf: [4 * 64 + 3]u8 = undefined;
    const block_len = std.simd.suggestVectorLength(u8) orelse 16;
    const longest = @min(4 * block_len + 3, buf.len);
    for (0..longest + 1) |len| {
        const bytes = buf[0..len];
        for ([_][]const u8{ "\u{41b}", "\u{4e1c}", "\u{1f41b}", "\u{85}" }, [_]bool{ false, false, false, true }) |piece, refused| {
            if (piece.len > len) continue;
            for (0..len - piece.len + 1) |at| {
                @memset(bytes, 'x');
                @memcpy(bytes[at..][0..piece.len], piece);
                if (refused) {
                    try std.testing.expectError(error.ControlInText, checkText(bytes));
                } else {
                    try checkText(bytes);
                }
            }
        }
    }
}

test "checkText refuses what the byte loop refuses, at every length and offset" {
    // Every length up to four vectors and a tail, with every awkward byte at
    // every offset, so the overlapping last block and the short scalar path
    // are both asked.
    var buf: [4 * 64 + 3]u8 = undefined;
    const block_len = std.simd.suggestVectorLength(u8) orelse 16;
    const longest = @min(4 * block_len + 3, buf.len);
    for (0..longest + 1) |len| {
        const bytes = buf[0..len];
        @memset(bytes, 'x');
        try checkText(bytes);
        for ([_]u8{ 0x00, 0x1b, 0x1f, ' ', '~', 0x7f, 0x80, 0x9f, 0xa0, 0xff }) |byte| {
            for (0..len) |at| {
                @memset(bytes, 'x');
                bytes[at] = byte;
                const refused = byte < 0x20 or (byte >= 0x7f and byte <= 0x9f);
                if (refused) {
                    try std.testing.expectError(error.ControlInText, checkText(bytes));
                } else {
                    try checkText(bytes);
                }
            }
        }
    }
}

test "writeChecked writes every part, or nothing when a checked part holds a control" {
    const block_len = std.simd.suggestVectorLength(u8) orelse 16;
    var text: [4 * 64 + 3]u8 = undefined;
    const longest = @min(4 * block_len + 3, text.len);
    var room: [2 * text.len]u8 = undefined;
    var tight: [8]u8 = undefined;
    for (0..longest + 1) |len| {
        @memset(text[0..len], 'x');
        for (0..len + 1) |at| {
            if (at < len) text[at] = 0x1b;
            const refused = at < len;
            // Room for all of it, so the copy checks; then a buffer too
            // small for it, so the check comes first.
            var roomy: Writer = .fixed(&room);
            try roomy.writeAll("ok");
            var small: Writer = .fixed(&tight);
            try small.writeAll("ok");
            inline for (.{ &roomy, &small }) |w| {
                const result = writeChecked(&.{ false, true, false }, w, .{ "<", text[0..len], ">" });
                if (refused) {
                    try std.testing.expectError(error.ControlInText, result);
                    try std.testing.expectEqualStrings("ok", w.buffered());
                } else if (w == &small and len + 4 > tight.len) {
                    try std.testing.expectError(error.WriteFailed, result);
                } else {
                    try result;
                    try std.testing.expectEqualStrings("ok<", w.buffered()[0..3]);
                    try std.testing.expectEqualStrings(text[0..len], w.buffered()[3..][0..len]);
                    try std.testing.expectEqualStrings(">", w.buffered()[3 + len ..]);
                }
            }
            if (at < len) text[at] = 'x';
        }
    }
}
