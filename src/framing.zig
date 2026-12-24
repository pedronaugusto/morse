//! Where a control sequence or a control string in a byte stream ends, and
//! what its parts are.
//!
//! The reading half of what every writer in this package spells: a program
//! that reads a terminal's output back -- an emulator checking a renderer, a
//! recorder, a multiplexer -- frames `CSI ... final` and `OSC ... ST` here
//! rather than restating the grammar. `KeyParser` frames its control strings
//! with the same code.
//!
//! Both framers are streaming: they say when the bytes do not yet hold the
//! whole of a sequence, so a caller that read half of one keeps it and asks
//! again when more arrives. Neither allocates or copies; what they return
//! borrows the bytes they were given.

const std = @import("std");
const aegis = @import("aegis");

/// A framed byte count, distinct from a parameter or element index.
pub const ByteCount = aegis.units.Bytes(usize);
const seq = @import("seq.zig");

/// One control sequence, `CSI [marker] parameters [intermediates] final`,
/// framed.
///
/// A C0 control may stand anywhere inside one: a terminal executes it and
/// goes on reading the sequence, and ignores a `DEL`. `CAN`, `SUB` and `ESC`
/// are the ones that abandon it. Such a control stays in the slice it stands
/// in, `param` reads past it, and `controls` gives those to execute.
pub const Csi = struct {
    /// The private marker, `<`, `=`, `>` or `?`, written straight after the
    /// `CSI`; zero for none.
    marker: u8,
    /// Everything between the `CSI` and the byte that ended or abandoned the
    /// sequence. Borrowed.
    body: []const u8,
    /// The parameter bytes: digits, `;` between parameters and `:` between
    /// the sub-parameters of one. Borrowed.
    params: []const u8,
    /// The intermediate bytes, 0x20 to 0x2f, between the parameters and the
    /// final byte: the space of `CSI 2 SP q`. Borrowed.
    intermediates: []const u8,
    /// The final byte, 0x40 to 0x7e, which says what the sequence is.
    ///
    /// Zero for a sequence that says nothing and is only read past. One is a
    /// sequence abandoned by a byte that cannot stand in it -- `ESC`, `CAN`,
    /// `SUB`, a byte past ASCII: it ends in front of that byte, which is read
    /// again as whatever it begins. The other is one with a parameter byte
    /// behind an intermediate, or a private marker anywhere but straight after
    /// the `CSI`, which the grammar has no place for: a terminal ignores all
    /// of it, its last byte included.
    final: u8,
    /// How many bytes the sequence took, from the `ESC` through the byte
    /// that ended it, or up to the byte that abandoned it.
    len: ByteCount,

    /// The parameter at `index`, counting from zero, as a number: the field
    /// between the `index`th and the next `;`, up to any `:` in it.
    ///
    /// Null when there is no such field, when it is empty -- which ECMA-48
    /// says means the sequence's own default, so the caller supplies it --
    /// and when it is not a number that fits in a `u32`.
    pub fn param(c: Csi, index: usize) ?u32 {
        var fields = std.mem.splitScalar(u8, c.params, ';');
        var at: usize = 0;
        while (fields.next()) |field| : (at += 1) {
            if (at == index) return fieldNumber(std.mem.sliceTo(field, ':'), null);
        }
        return null;
    }

    /// The C0 controls inside the sequence, in order: what a terminal
    /// executes before it acts on the sequence itself.
    pub fn controls(c: Csi) Controls {
        return .{ .rest = c.body };
    }

    /// The C0 controls of one sequence, one at a time.
    pub const Controls = struct {
        /// The part of the sequence not yet read.
        rest: []const u8,

        /// The next control, or null when there are none left.
        pub fn next(it: *Controls) ?u8 {
            while (it.rest.len != 0) {
                const b = it.rest[0];
                it.rest = it.rest[1..];
                if (b < 0x20) return b;
            }
            return null;
        }
    };
};

/// The number one field of a control sequence's parameters spells, the bytes
/// between two separators, read past a control that stands among its digits.
///
/// `empty` for a field that holds no digit and nothing but such controls.
/// Null for one that is not a number, or not one that fits in a `u32`.
pub fn fieldNumber(field: []const u8, empty: ?u32) ?u32 {
    var value: ?u32 = null;
    for (field) |b| {
        if (standsInside(b)) continue;
        if (b < '0' or b > '9') return null;
        const scaled = aegis.int.Checked(u32).init(value orelse 0).mul(10) catch return null;
        value = (scaled.add(@as(u32, b - '0')) catch return null).raw();
    }
    return value orelse empty;
}

/// Whether `b` inside a control sequence or a short escape leaves it open: a
/// C0 control, which a terminal executes where it stands, or `DEL`, which it
/// ignores. `ESC`, `CAN` and `SUB` do not.
pub fn standsInside(b: u8) bool {
    return switch (b) {
        seq.can, seq.sub, seq.esc => false,
        0x7f => true,
        else => b < 0x20,
    };
}

/// Frames the control sequence at the front of `bytes`.
///
/// `bytes` starts with the `CSI`, `ESC [`, and may run on past the sequence;
/// `Csi.len` says where it ended. Null when `bytes` does not start with a
/// `CSI`, or does not yet hold the byte that ends it.
pub fn parseCsi(bytes: []const u8) ?Csi {
    if (bytes.len < 2 or bytes[0] != seq.esc or bytes[1] != '[') return null;
    var i: usize = 2;
    while (i < bytes.len and standsInside(bytes[i])) : (i += 1) {}
    var marker: u8 = 0;
    if (i < bytes.len and bytes[i] >= '<' and bytes[i] <= '?') {
        marker = bytes[i];
        i += 1;
    }
    const params_start = i;
    var misplaced = false;
    while (i < bytes.len and ((bytes[i] >= 0x30 and bytes[i] <= 0x3f) or standsInside(bytes[i]))) : (i += 1) {
        if (bytes[i] >= '<' and bytes[i] <= '?') misplaced = true;
    }
    const params_end = i;
    while (i < bytes.len and ((bytes[i] >= 0x20 and bytes[i] <= 0x2f) or standsInside(bytes[i]))) : (i += 1) {}
    const intermediates_end = i;
    // Only a parameter byte behind an intermediate leaves anything to read
    // here, up to the byte that ends what a terminal then ignores.
    while (i < bytes.len and ((bytes[i] >= 0x20 and bytes[i] <= 0x3f) or standsInside(bytes[i]))) : (i += 1) {}
    if (i >= bytes.len) return null;
    const ended = bytes[i] >= 0x40 and bytes[i] <= 0x7e;
    return .{
        .marker = marker,
        .body = bytes[2..i],
        .params = bytes[params_start..params_end],
        .intermediates = bytes[params_end..intermediates_end],
        .final = if (ended and !misplaced and i == intermediates_end) bytes[i] else 0,
        .len = ByteCount.fromRaw(if (ended) i + 1 else i),
    };
}

/// One control string -- `OSC`, `DCS`, `SOS`, `PM` or `APC` and what it
/// carries up to its terminator -- framed.
pub const ControlString = struct {
    /// The byte after the `ESC` that says which: `]` for OSC, `P` for DCS,
    /// `X` for SOS, `^` for PM, `_` for APC.
    introducer: u8,
    /// What the string carries, between the introducer and the terminator.
    /// Borrowed.
    body: []const u8,
    /// How many bytes the string took, from the `ESC` through its
    /// terminator, or up to the byte that abandoned it.
    len: ByteCount,
    /// Whether a terminator ended it. False for a string abandoned by an
    /// `ESC` that does not begin an `ST`, which is the next sequence
    /// beginning, or by `CAN` or `SUB`, which cancel the string and put the
    /// terminal back to reading text. The string ends in front of that byte,
    /// unfinished, and what it carried is not to be acted on.
    terminated: bool,
};

/// Frames the control string at the front of `bytes`.
///
/// `ST` is the terminator the standard names and `BEL` the one xterm has
/// always accepted, so both end a string here; this package writes `ST`
/// everywhere it has the choice. `CAN`, `SUB` and any other `ESC` abandon the
/// string, which then ends in front of them. `bytes` starts with the `ESC`
/// and may run on past the string. Null when `bytes` does not start with one
/// of the five introducers, or does not yet hold the byte that ends it --
/// which includes a final `ESC` whose next byte has not arrived.
pub fn parseControlString(bytes: []const u8) ?ControlString {
    return resumeControlString(bytes, 0);
}

/// `parseControlString` for a caller that asked before, with less of the
/// same bytes, and got null: the first `seen` of them, which it has read and
/// which end on no `ESC`, are not read again.
pub fn resumeControlString(bytes: []const u8, seen: usize) ?ControlString {
    if (bytes.len < 2 or bytes[0] != seq.esc) return null;
    switch (bytes[1]) {
        ']', 'P', 'X', '^', '_' => {},
        else => return null,
    }
    var i: usize = @max(2, seen);
    while (i < bytes.len) : (i += 1) {
        // How long the terminator is; an abandoned string has none.
        const terminator: usize = switch (bytes[i]) {
            seq.bel => 1,
            seq.esc => if (i + 1 >= bytes.len) return null else if (bytes[i + 1] == '\\') 2 else 0,
            seq.can, seq.sub => 0,
            else => continue,
        };
        return .{
            .introducer = bytes[1],
            .body = bytes[2..i],
            .len = ByteCount.fromRaw(i + terminator),
            .terminated = terminator != 0,
        };
    }
    return null;
}

const testing = std.testing;

test "a control sequence frames into its marker, parameters, intermediates and final" {
    const c = parseCsi("\x1b[?25;7hrest").?;
    try testing.expectEqual(@as(u8, '?'), c.marker);
    try testing.expectEqualStrings("25;7", c.params);
    try testing.expectEqualStrings("", c.intermediates);
    try testing.expectEqual(@as(u8, 'h'), c.final);
    try testing.expectEqual(@as(usize, 8), c.len.raw());

    const shape = parseCsi("\x1b[5 q").?;
    try testing.expectEqual(@as(u8, 0), shape.marker);
    try testing.expectEqualStrings(" ", shape.intermediates);
    try testing.expectEqual(@as(u8, 'q'), shape.final);
    try testing.expectEqual(@as(?u32, 5), shape.param(0));

    const bare = parseCsi("\x1b[m").?;
    try testing.expectEqualStrings("", bare.params);
    try testing.expectEqual(@as(usize, 3), bare.len.raw());
}

test "a control sequence not all here yet is not framed" {
    for ([_][]const u8{ "", "\x1b", "\x1b[", "\x1b[?", "\x1b[12;4", "\x1b[2 " }) |bytes| {
        try testing.expect(parseCsi(bytes) == null);
    }
    try testing.expect(parseCsi("\x1b]8;;\x1b\\") == null);
    try testing.expect(parseCsi("[1m") == null);
}

test "a byte that cannot end a control sequence abandons it in front of that byte" {
    const c = parseCsi("\x1b[12\x1b[1m").?;
    try testing.expectEqual(@as(u8, 0), c.final);
    try testing.expectEqual(@as(usize, 4), c.len.raw());
    try testing.expectEqualStrings("12", c.params);
}

test "a parameter byte behind an intermediate makes a sequence to ignore, through its last byte" {
    const c = parseCsi("\x1b[4 1\n;2$mX").?;
    try testing.expectEqual(@as(u8, 0), c.final);
    try testing.expectEqual(@as(usize, 10), c.len.raw());
    try testing.expectEqualStrings("4 1\n;2$", c.body);
    try testing.expectEqualStrings("4", c.params);
    try testing.expectEqualStrings(" ", c.intermediates);
    var controls = c.controls();
    try testing.expectEqual(@as(?u8, '\n'), controls.next());
    try testing.expectEqual(@as(?u8, null), controls.next());

    // Not here whole, and abandoned part way like any other.
    try testing.expect(parseCsi("\x1b[ 1") == null);
    try testing.expectEqual(@as(usize, 4), parseCsi("\x1b[ 1\x1b[m").?.len.raw());
}

test "a private marker behind the first place makes a sequence to ignore, through its last byte" {
    for ([_][]const u8{ "\x1b[1;?mX", "\x1b[1<;3mX", "\x1b[??1hX", "\x1b[?1;=2 hX", "\x1b[\n1\n>mX" }) |bytes| {
        const c = parseCsi(bytes).?;
        try testing.expectEqual(@as(u8, 0), c.final);
        try testing.expectEqual(bytes.len - 1, c.len.raw());
    }
    for ([_][]const u8{ "\x1b[?1h", "\x1b[<0;1;2M", "\x1b[>4;2m", "\x1b[\n=1u" }) |bytes| {
        const c = parseCsi(bytes).?;
        try testing.expectEqual(bytes[bytes.len - 1], c.final);
        try testing.expect(c.marker != 0);
    }
}

test "a C0 control inside a control sequence leaves it open, and is there to execute" {
    const c = parseCsi("\x1b[\r?3\n1;\x7f4\t m").?;
    try testing.expectEqual(@as(u8, '?'), c.marker);
    try testing.expectEqual(@as(u8, 'm'), c.final);
    try testing.expectEqual(@as(usize, 13), c.len.raw());
    try testing.expectEqual(@as(?u32, 31), c.param(0));
    try testing.expectEqual(@as(?u32, 4), c.param(1));
    try testing.expectEqualStrings(" ", c.intermediates);
    var controls = c.controls();
    for ("\r\n\t") |control| try testing.expectEqual(@as(?u8, control), controls.next());
    try testing.expectEqual(@as(?u8, null), controls.next());

    // It does not end one either.
    try testing.expect(parseCsi("\x1b[3\n") == null);
    for ([_]u8{ seq.can, seq.sub, seq.esc, 0x80 }) |b| {
        const cut = parseCsi(&.{ seq.esc, '[', '3', b, 'm' }).?;
        try testing.expectEqual(@as(u8, 0), cut.final);
        try testing.expectEqual(@as(usize, 3), cut.len.raw());
    }
}

test "a parameter is its field up to any sub-parameter, and missing or empty is null" {
    const c = parseCsi("\x1b[12;;4:3;x9;99999999999H").?;
    try testing.expectEqual(@as(?u32, 12), c.param(0));
    try testing.expectEqual(@as(?u32, null), c.param(1));
    try testing.expectEqual(@as(?u32, 4), c.param(2));
    try testing.expectEqual(@as(?u32, null), c.param(4));
    try testing.expectEqual(@as(?u32, null), c.param(5));
    try testing.expectEqual(@as(?u32, null), c.param(6));
}

test "a control string ends at ST or BEL, and an ESC that is not ST abandons it" {
    const st = parseControlString("\x1b]8;;https://x\x1b\\after").?;
    try testing.expectEqual(@as(u8, ']'), st.introducer);
    try testing.expectEqualStrings("8;;https://x", st.body);
    try testing.expectEqual(@as(usize, 16), st.len.raw());
    try testing.expect(st.terminated);

    const bel = parseControlString("\x1b_Gi=1;OK\x07").?;
    try testing.expectEqual(@as(u8, '_'), bel.introducer);
    try testing.expectEqualStrings("Gi=1;OK", bel.body);
    try testing.expectEqual(@as(usize, 10), bel.len.raw());
    try testing.expect(bel.terminated);

    const cut = parseControlString("\x1b]0;tit\x1b[A").?;
    try testing.expect(!cut.terminated);
    try testing.expectEqual(@as(usize, 7), cut.len.raw());
    try testing.expectEqualStrings("0;tit", cut.body);
}

test "CAN and SUB abandon a control string in front of themselves" {
    for ([_]u8{ seq.can, seq.sub }) |cancel| {
        for ("]PX^_") |introducer| {
            const cut = parseControlString(&.{ seq.esc, introducer, '0', ';', 'x', cancel, 'a', seq.bel }).?;
            try testing.expect(!cut.terminated);
            try testing.expectEqual(@as(usize, 5), cut.len.raw());
            try testing.expectEqualStrings("0;x", cut.body);
        }
    }
}

test "a control string framed from where the last read ended is the one framed whole" {
    for ([_][]const u8{ "\x1b]0;tit\x1b\\after", "\x1b_G;AA\x07", "\x1bPq\x1b[A", "\x1b]x\x18y" }) |bytes| {
        const whole = parseControlString(bytes).?;
        var held: usize = 0;
        while (parseControlString(bytes[0..held]) == null) : (held += 1) {
            const seen = held -| 1;
            try testing.expectEqualDeep(whole, resumeControlString(bytes, seen).?);
        }
        try testing.expect(held > 2);
    }
}

test "a control string not all here yet is not framed" {
    for ([_][]const u8{ "", "\x1b", "\x1b]", "\x1b]8;;u", "\x1bP1+r\x1b", "\x1b[1m", "\x1bOA" }) |bytes| {
        try testing.expect(parseControlString(bytes) == null);
    }
}

test "fuzz framing a control sequence: what it frames lies inside the bytes, and frames again the same" {
    const fuzz = @import("shakedown");
    const examples = [_][]const u8{ "\x1b[?62;4;22c", "\x1b[2 q", "\x1b[12;40R", "\x1b[<0;10;5M", "\x1b[3\n1m", "\x1b[ 1m", "\x1b[" };
    const property = struct {
        fn inside(bytes: []const u8, part: []const u8) bool {
            if (part.len == 0) return true;
            return @intFromPtr(part.ptr) >= @intFromPtr(bytes.ptr) and @intFromPtr(part.ptr) + part.len <= @intFromPtr(bytes.ptr) + bytes.len;
        }

        fn holds(bytes: []const u8) !void {
            const csi = parseCsi(bytes) orelse return;
            const len = csi.len.raw();
            try std.testing.expect(len >= 2 and len <= bytes.len);
            try std.testing.expect(inside(bytes[0..len], csi.body));
            try std.testing.expect(inside(csi.body, csi.params));
            try std.testing.expect(inside(bytes[0..len], csi.intermediates));
            // An abandoned sequence ends in front of the byte that abandoned it, so alone it is not yet whole,
            // and one read past to its last byte has no final byte to compare.
            if (csi.final == 0) return;
            const again = parseCsi(bytes[0..len]) orelse return error.TestUnexpectedResult;
            try std.testing.expectEqual(len, again.len.raw());
            try std.testing.expectEqual(csi.final, again.final);
        }

        fn body(_: void, case: *fuzz.Case) !void {
            var input: [64]u8 = undefined;
            try holds(fuzz.gen.mutated(case.source, &input, &examples));
        }
    };
    for (examples) |example| try property.holds(example);
    try fuzz.check(std.testing.allocator, {}, property.body, .{});
}
