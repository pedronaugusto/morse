//! What kitty's notification and clipboard protocols share: a packet of
//! `key=value` pairs parted by `:`, a `;` and a payload, their identifiers,
//! and lists that are sent joined in base64.

const std = @import("std");
const base64 = @import("base64.zig");
const seq = @import("seq.zig");
const strings = @import("strings.zig");

const Writer = std.Io.Writer;

/// `OSC number ; key=value:key=value ; payload ST`, framed.
pub const Packet = struct {
    /// Everything behind the number and its `;`. Borrowed.
    body: []const u8,

    /// Reads one whole sequence with this number. Null for any other
    /// sequence, for one that holds a control, and for one with a field that
    /// has no `=`, which kitty's own reader refuses too.
    pub fn parse(bytes: []const u8, comptime number: []const u8) ?Packet {
        const prefix = seq.osc ++ number ++ ";";
        if (!std.mem.startsWith(u8, bytes, prefix)) return null;
        const body = seq.stripStringTerminator(bytes[prefix.len..]) orelse return null;
        if (strings.hasControl(body)) return null;
        const packet: Packet = .{ .body = body };
        const pairs = packet.metadata();
        if (pairs.len == 0) return packet;
        var fields = std.mem.splitScalar(u8, pairs, ':');
        while (fields.next()) |field| if (std.mem.findScalar(u8, field, '=') == null) return null;
        return packet;
    }

    /// The pairs, without the payload.
    pub fn metadata(packet: Packet) []const u8 {
        return std.mem.sliceTo(packet.body, ';');
    }

    /// What follows the pairs, empty when there is nothing.
    pub fn payload(packet: Packet) []const u8 {
        const pairs = packet.metadata();
        return if (pairs.len == packet.body.len) "" else packet.body[pairs.len + 1 ..];
    }

    /// The value of a key, of the last pair with it, or null when there is
    /// none.
    pub fn value(packet: Packet, key: []const u8) ?[]const u8 {
        var found: ?[]const u8 = null;
        var fields = std.mem.splitScalar(u8, packet.metadata(), ':');
        while (fields.next()) |field| {
            const equals = std.mem.findScalar(u8, field, '=') orelse continue;
            if (std.mem.eql(u8, field[0..equals], key)) found = field[equals + 1 ..];
        }
        return found;
    }
};

/// Whether `text` is an identifier both protocols take: one or more of the
/// letters and digits of ASCII and `-`, `_`, `+` and `.`.
pub fn isIdentifier(text: []const u8) bool {
    for (text) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '_', '+', '.' => {},
        else => return false,
    };
    return text.len != 0;
}

/// Some texts read as one, with a separator between each two.
pub const Joined = struct {
    /// Private: the texts not yet begun, and the separator before each but
    /// the first.
    items: []const []const u8,
    /// Private.
    separator: []const u8,
    /// Private: what is left of the text or separator being read.
    rest: []const u8 = "",
    /// Private: whether `rest` is a separator, or nothing was read yet.
    between: bool = true,

    /// `items` joined by `separator`.
    pub fn init(items: []const []const u8, separator: []const u8) Joined {
        return .{ .items = items, .separator = separator };
    }

    /// The next bytes, as many as `out` holds; fewer only at the end.
    pub fn read(j: *Joined, out: []u8) []u8 {
        var n: usize = 0;
        while (true) {
            const taken = @min(j.rest.len, out.len - n);
            @memcpy(out[n..][0..taken], j.rest[0..taken]);
            n += taken;
            j.rest = j.rest[taken..];
            if (n == out.len or j.items.len == 0) return out[0..n];
            // A text follows a separator, and a separator a text unless it
            // was the last.
            if (j.between) {
                j.rest = j.items[0];
                j.between = false;
                if (j.items.len == 1) j.items = &.{};
            } else {
                j.items = j.items[1..];
                j.rest = j.separator;
                j.between = true;
            }
        }
    }
};

/// Writes `items` joined by `separator` in base64, as one text.
pub fn writeJoined(w: *Writer, items: []const []const u8, separator: []const u8) Writer.Error!void {
    var joined: Joined = .init(items, separator);
    var block: [384]u8 = undefined;
    while (true) {
        const bytes = joined.read(&block);
        try base64.write(w, bytes);
        if (bytes.len != block.len) return;
    }
}

const testing = std.testing;

test "a packet is read into its pairs and its payload" {
    const packet = Packet.parse("\x1b]99;i=a:p=close:i=b;pay=load:x\x1b\\", "99").?;
    try testing.expectEqualStrings("b", packet.value("i").?);
    try testing.expectEqualStrings("close", packet.value("p").?);
    try testing.expect(packet.value("x") == null);
    try testing.expect(packet.value("pay") == null);
    try testing.expectEqualStrings("pay=load:x", packet.payload());

    const bare = Packet.parse("\x1b]99;;hi\x07", "99").?;
    try testing.expectEqualStrings("", bare.metadata());
    try testing.expectEqualStrings("hi", bare.payload());
    try testing.expectEqualStrings("", Packet.parse("\x1b]99;i=a\x07", "99").?.payload());
}

test "what is no packet of the number is null" {
    for ([_][]const u8{
        "",
        "\x1b]99",
        "\x1b]99;i=a;",
        "\x1b]98;i=a;\x07",
        "\x1b]990;i=a;\x07",
        "\x1b]99;i;\x07",
        "\x1b]99;i=a:;\x07",
        "\x1b]99;i=a;b\nc\x07",
        "\x1b]99;i=a;b\x07c\x07",
        "\x1b]99;i=a;b\x9cc\x07",
    }) |bytes| try testing.expect(Packet.parse(bytes, "99") == null);
}

test "identifiers keep to the alphabet both protocols take" {
    for ([_][]const u8{ "a", "build-1.2_3+4", "0" }) |good| try testing.expect(isIdentifier(good));
    for ([_][]const u8{ "", "a b", "a:b", "a;b", "a=b", "a/b", "caf\u{e9}", "a\x1b" }) |bad| try testing.expect(!isIdentifier(bad));
}

test "joined texts read the same through a buffer of any size" {
    const cases = [_]struct { items: []const []const u8, joined: []const u8 }{
        .{ .items = &.{}, .joined = "" },
        .{ .items = &.{""}, .joined = "" },
        .{ .items = &.{"one"}, .joined = "one" },
        .{ .items = &.{ "", "" }, .joined = "--" },
        .{ .items = &.{ "a", "", "bcd", "e" }, .joined = "a----bcd--e" },
    };
    for (cases) |case| for (1..14) |size| {
        var joined: Joined = .init(case.items, "--");
        var got: [32]u8 = undefined;
        var n: usize = 0;
        while (true) {
            const bytes = joined.read(got[n..][0..size]);
            n += bytes.len;
            if (bytes.len != size) break;
        }
        try testing.expectEqualStrings(case.joined, got[0..n]);
    };
}

test "a long list in base64 is the base64 of its joined text" {
    const items: [200][]const u8 = @splat("text/plain");
    var plain: [200 * 11 - 1]u8 = undefined;
    var joined: Joined = .init(&items, " ");
    try testing.expectEqual(plain.len, joined.read(&plain).len);
    var expected: Writer.Allocating = .init(testing.allocator);
    defer expected.deinit();
    try base64.write(&expected.writer, &plain);
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeJoined(&out.writer, &items, " ");
    try testing.expectEqualStrings(expected.written(), out.written());
}
