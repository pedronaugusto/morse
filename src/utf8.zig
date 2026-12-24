//! UTF-8 read a codepoint at a time: one whole sequence decoded through the
//! fixed-size standard APIs, and what stands at the front of a byte string,
//! the C1 controls told apart from text in both their forms.
const std = @import("std");
const aegis = @import("aegis");

pub const DecodeError = error{ Utf8ExpectedContinuation, Utf8OverlongEncoding, Utf8EncodesSurrogateHalf, Utf8CodepointTooLarge };

pub fn decode(bytes: []const u8) DecodeError!u21 {
    aegis.assert.invariant(bytes.len >= 1, "bytes.len >= 1");
    aegis.assert.invariant(bytes.len <= 4, "bytes.len <= 4");
    return switch (bytes.len) {
        1 => bytes[0],
        2 => std.unicode.utf8Decode2(bytes[0..2].*),
        3 => std.unicode.utf8Decode3(bytes[0..3].*),
        4 => std.unicode.utf8Decode4(bytes[0..4].*),
        else => unreachable,
    };
}

/// What the codepoint at the front of a byte string is.
pub const Codepoint = union(enum) {
    /// Text this many bytes long.
    text: usize,
    /// A C1 control, U+0080 to U+009F, this many bytes long.
    control: usize,
    /// Not UTF-8 at its first byte. One in 0x80 to 0x9F is a C1 control in
    /// its eight-bit form.
    invalid,
    /// The start of a codepoint, cut short: some bytes behind these make
    /// them one.
    partial,
};

/// What the codepoint at the front of `bytes`, which holds one at least, is.
pub fn codepoint(bytes: []const u8) Codepoint {
    const n = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return .invalid;
    if (n == 1) return .{ .text = 1 };
    if (bytes.len < n) return if (begins(bytes)) .partial else .invalid;
    const cp = decode(bytes[0..n]) catch return .invalid;
    if (cp >= 0x80 and cp <= 0x9f) return .{ .control = n };
    return .{ .text = n };
}

/// Whether `bytes`, a lead byte and fewer than it asks for in all, are the
/// start of a codepoint. A lead byte no codepoint has, and a second byte that
/// would make an overlong form, a surrogate half or a number past Unicode,
/// are the start of none, whatever follows.
fn begins(bytes: []const u8) bool {
    if (bytes[0] < 0xc2 or bytes[0] > 0xf4) return false;
    if (bytes.len == 1) return true;
    const second = bytes[1];
    const goes_on = switch (bytes[0]) {
        0xe0 => second >= 0xa0 and second <= 0xbf,
        0xed => second >= 0x80 and second <= 0x9f,
        0xf0 => second >= 0x90 and second <= 0xbf,
        0xf4 => second >= 0x80 and second <= 0x8f,
        else => second >= 0x80 and second <= 0xbf,
    };
    if (!goes_on) return false;
    for (bytes[2..]) |b| if (b < 0x80 or b > 0xbf) return false;
    return true;
}

test "bytes are a codepoint cut short exactly when some bytes behind them finish it" {
    for (0xc0..0xf8) |lead| {
        const n = try std.unicode.utf8ByteSequenceLength(@intCast(lead));
        for (0..0x100) |second| {
            const start = [2]u8{ @intCast(lead), @intCast(second) };
            for (1..@min(n, 3)) |len| {
                // Between them, a second byte every lead byte of a codepoint
                // takes, and any later one.
                var finished = false;
                for ([_]u8{ 0x80, 0x90, 0xa0 }) |fill| {
                    var whole: [4]u8 = @splat(fill);
                    @memcpy(whole[0..len], start[0..len]);
                    if (std.unicode.utf8ValidateSlice(whole[0..n])) finished = true;
                }
                try std.testing.expectEqual(finished, codepoint(start[0..len]) == .partial);
                if (!finished) try std.testing.expect(codepoint(start[0..len]) == .invalid);
            }
        }
    }
}
