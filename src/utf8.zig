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
    /// UTF-8 so far, and cut short.
    partial,
};

/// What the codepoint at the front of `bytes`, which holds one at least, is.
pub fn codepoint(bytes: []const u8) Codepoint {
    const n = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return .invalid;
    if (n == 1) return .{ .text = 1 };
    if (bytes.len < n) {
        // Only cut short if what is there is a valid start.
        for (bytes[1..]) |b| if (b & 0xc0 != 0x80) return .invalid;
        return .partial;
    }
    const cp = decode(bytes[0..n]) catch return .invalid;
    if (cp >= 0x80 and cp <= 0x9f) return .{ .control = n };
    return .{ .text = n };
}
