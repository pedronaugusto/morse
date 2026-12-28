//! The clipboard by type: kitty's clipboard protocol, OSC 5522
//! (https://sw.kovidgoyal.net/kitty/clipboard/).
//!
//! `clipboardWrite` and `clipboardRequest` (OSC 52) carry text and nothing
//! else. Here a program offers one thing in several types, a picture as PNG
//! and its path as text, asks which types there are, and reads the one it
//! wants. The terminal answers each request, so a program knows a write was
//! done or why it was not.
//!
//! With the mode `pasteTypes` on, a paste is announced here too: the terminal
//! sends the types there are, as an answer nobody asked for, and the program
//! asks for one of them.
//!
//! What this file will never hold: the data of an answer. It arrives in
//! packets, and what is kept of them is the caller's.

const std = @import("std");
const base64 = @import("base64.zig");
const metadata = @import("metadata.zig");
const seq = @import("seq.zig");

const Writer = std.Io.Writer;

/// Why a request was not written. Nothing has gone out for the last two.
pub const Error = Writer.Error || error{
    /// `Options.id` holds more than letters, digits, `-`, `_`, `+` and `.`.
    InvalidIdentifier,
    /// A type is empty, `.`, or holds a space or anything but the characters
    /// of ASCII that can be seen.
    InvalidType,
};

/// What every request may say.
pub const Options = struct {
    /// The primary selection rather than the clipboard.
    primary: bool = false,
    /// The program's own name for the request, which each answer repeats:
    /// letters, digits, `-`, `_`, `+` and `.`. Empty for none.
    id: []const u8 = "",
    /// What spares the user a question the terminal would ask, or null.
    grant: ?Grant = null,

    /// A password for the terminal to know the program by. The user may
    /// allow it for good when first asked.
    pub const Grant = struct {
        /// The password: one the program made up and keeps for itself, or
        /// the one a paste came with, `Report.password`, which is good once.
        password: []const u8,
        /// What the user is told the program is called. The protocol has the
        /// terminal pass over a password without a name. With the password
        /// of a paste it is `paste_name`.
        name: []const u8,

        /// The name the protocol gives the use of a paste's password.
        pub const paste_name = "Paste event";
    };
};

/// One type of what is written, and its data.
pub const Item = struct {
    /// The MIME type, such as `text/plain` or `image/png`.
    type: []const u8,
    /// The data itself.
    data: []const u8,
    /// Other types the same data is offered as.
    aliases: []const []const u8 = &.{},
};

/// The most data bytes in one packet. The protocol allows 4096 before
/// base64; this is the most that is whole groups of three.
const chunk_bytes = 4095;

/// The type that stands for the list of types.
const listing = ".";

/// A buffer for a `KeyParser` that every packet of an answer fits: 4096 data
/// bytes in base64, and more for the type, the identifier and the password
/// than terminals take.
pub const parser_buffer_len: usize = 8192;

/// Asks for the clipboard's contents in each of `types`, the one wanted most
/// first: `OSC 5522 ; type=read ; <base64 of the types> ST`.
///
/// The answer is a `Report` with status `ok`, then `data` for each packet of
/// each type there is, then `done`; or one that says why not. A type the
/// clipboard does not have gets no packet.
pub fn request(w: *Writer, types: []const []const u8, options: Options) Error!void {
    for (types) |t| if (!isType(t)) return error.InvalidType;
    try requestList(w, types, options);
}

/// Asks which types the clipboard has. The answer is that of `request`, and
/// its one packet of data is the list, for which `Report.isListing` is true
/// and which `listed` takes apart.
pub fn requestTypes(w: *Writer, options: Options) Error!void {
    try requestList(w, &.{listing}, options);
}

fn requestList(w: *Writer, types: []const []const u8, options: Options) Error!void {
    if (options.id.len != 0 and !metadata.isIdentifier(options.id)) return error.InvalidIdentifier;
    try open(w, "read", options);
    try w.writeByte(';');
    try metadata.writeJoined(w, types, " ");
    try w.writeAll(seq.st);
}

/// Puts `items` on the clipboard, all of them in the place of what was
/// there; with none, it is emptied.
///
/// The data goes in packets of 4095 bytes between a `type=write` that begins
/// and a `type=wdata` without a type that ends: until then the clipboard is
/// as it was. The answer is a `Report` with `operation` `write` and status
/// `done`, or one that says why not.
pub fn write(w: *Writer, items: []const Item, options: Options) Error!void {
    if (options.id.len != 0 and !metadata.isIdentifier(options.id)) return error.InvalidIdentifier;
    for (items) |item| {
        if (!isType(item.type)) return error.InvalidType;
        for (item.aliases) |alias| if (!isType(alias)) return error.InvalidType;
    }
    try open(w, "write", options);
    try w.writeAll(seq.st);
    // The packets that follow belong to the write that was begun, and say
    // no more than whose they are.
    const follow: Options = .{ .id = options.id };
    for (items) |item| {
        var rest = item.data;
        while (true) {
            const chunk = rest[0..@min(rest.len, chunk_bytes)];
            rest = rest[chunk.len..];
            try openType(w, "wdata", follow, item.type);
            if (chunk.len != 0) try w.writeByte(';');
            try base64.write(w, chunk);
            try w.writeAll(seq.st);
            if (rest.len == 0) break;
        }
        if (item.aliases.len != 0) {
            try openType(w, "walias", follow, item.type);
            try w.writeByte(';');
            try metadata.writeJoined(w, item.aliases, " ");
            try w.writeAll(seq.st);
        }
    }
    try open(w, "wdata", follow);
    try w.writeAll(seq.st);
}

fn open(w: *Writer, comptime operation: []const u8, options: Options) Writer.Error!void {
    try w.writeAll(seq.osc ++ "5522;type=" ++ operation);
    if (options.primary) try w.writeAll(":loc=primary");
    if (options.id.len != 0) {
        try w.writeAll(":id=");
        try w.writeAll(options.id);
    }
    if (options.grant) |grant| {
        try w.writeAll(":pw=");
        try base64.write(w, grant.password);
        try w.writeAll(":name=");
        try base64.write(w, grant.name);
    }
}

fn openType(w: *Writer, comptime operation: []const u8, options: Options, mime: []const u8) Writer.Error!void {
    try open(w, operation, options);
    try w.writeAll(":mime=");
    try base64.write(w, mime);
}

/// Whether `text` can stand in the protocol's lists of types, which a space
/// parts, and is not the name of the list itself.
fn isType(text: []const u8) bool {
    for (text) |c| if (c <= ' ' or c >= 0x7f) return false;
    return text.len != 0 and !std.mem.eql(u8, text, listing);
}

/// One packet of the terminal's answer.
pub const Report = struct {
    /// Which request it answers.
    operation: Operation,
    /// What it says.
    status: Status,
    /// Private: the packet itself, which the functions below read.
    packet: metadata.Packet,

    /// What was asked.
    pub const Operation = enum {
        /// `request`, `requestTypes`, or nothing: a paste, with
        /// `pasteTypes` on.
        read,
        /// `write`.
        write,
    };

    /// How the request stands, by the names of the protocol.
    pub const Status = enum {
        /// `OK`: it is granted, and data follows.
        ok,
        /// `DATA`: this packet has some, in `data`.
        data,
        /// `DONE`: that was all, or the write is done.
        done,
        /// `EPERM`: the user or the configuration does not allow it.
        denied,
        /// `EBUSY`: another program is using the clipboard.
        busy,
        /// `ENOSYS`: there is no such selection here.
        unsupported,
        /// `EIO`: reading or writing the data failed.
        failed,
        /// `EINVAL`: the request was malformed.
        invalid,
        /// `EFBIG`: the data is more than the terminal takes.
        too_big,
        /// A status this package does not know. It ends the request.
        other,
    };

    /// The identifier of the request, or null when it had none.
    pub fn id(report: Report) ?[]const u8 {
        return report.packet.value("id");
    }

    /// Whether it is about the primary selection. A terminal says so in the
    /// first packet of an answer.
    pub fn isPrimary(report: Report) bool {
        return std.mem.eql(u8, report.packet.value("loc") orelse "", "primary");
    }

    /// The type of the data, decoded into `out`; empty when the packet names
    /// none. `out` of `typeLen` bytes is enough.
    pub fn typeInto(report: Report, out: []u8) error{NoSpaceLeft}![]u8 {
        return base64.decode(report.packet.value("mime") orelse "", out);
    }

    /// How many bytes `typeInto` writes.
    pub fn typeLen(report: Report) usize {
        return base64.decodedLen(report.packet.value("mime") orelse "");
    }

    /// Whether the data is the list of types `requestTypes` asks for, which
    /// `listed` takes apart once it is decoded.
    pub fn isListing(report: Report) bool {
        return std.mem.eql(u8, report.packet.value("mime") orelse "", "Lg==");
    }

    /// The password a paste came with, decoded into `out`, or empty when
    /// there is none. In `Options.grant` it lets the program read what was
    /// pasted without the user being asked, once, under the name
    /// `Options.Grant.paste_name`. `out` of `passwordLen` bytes is enough.
    pub fn password(report: Report, out: []u8) error{NoSpaceLeft}![]u8 {
        return base64.decode(report.packet.value("pw") orelse "", out);
    }

    /// How many bytes `password` writes.
    pub fn passwordLen(report: Report) usize {
        return base64.decodedLen(report.packet.value("pw") orelse "");
    }

    /// The packet's piece of the data, in base64, for a `Decoder`. Borrowed.
    pub fn data(report: Report) []const u8 {
        return report.packet.payload();
    }
};

/// Decodes the data of one type, a packet at a time. The protocol lets a
/// terminal cut the base64 of all of it anywhere, or encode each packet by
/// itself, and this reads both. A new type begins with a new one.
///
/// ```zig
/// .data => try contents.appendSlice(gpa, try decoder.decode(report.data(), &buffer)),
/// ```
pub const Decoder = base64.Decoder;

/// The types in a decoded list, one by one.
pub fn listed(text: []const u8) std.mem.TokenIterator(u8, .any) {
    return std.mem.tokenizeAny(u8, text, " \n");
}

/// Reads one packet of an answer. Null for anything else, what `request` and
/// `write` wrote included.
pub fn parse(bytes: []const u8) ?Report {
    const packet = metadata.Packet.parse(bytes, "5522") orelse return null;
    const operation: Report.Operation = std.meta.stringToEnum(Report.Operation, packet.value("type") orelse return null) orelse return null;
    const statuses = [_]struct { []const u8, Report.Status }{
        .{ "OK", .ok },
        .{ "DATA", .data },
        .{ "DONE", .done },
        .{ "EPERM", .denied },
        .{ "EBUSY", .busy },
        .{ "ENOSYS", .unsupported },
        .{ "EIO", .failed },
        .{ "EINVAL", .invalid },
        .{ "EFBIG", .too_big },
    };
    const name = packet.value("status") orelse return null;
    const status: Report.Status = for (statuses) |entry| {
        if (std.mem.eql(u8, entry[0], name)) break entry[1];
    } else .other;
    if (packet.value("id")) |id| if (!metadata.isIdentifier(id)) return null;
    for ([_][]const u8{ "mime", "pw" }) |key| {
        if (packet.value(key)) |encoded| if (!base64.isValid(encoded)) return null;
    }
    return .{ .operation = operation, .status = status, .packet = packet };
}

const testing = std.testing;

fn expectWritten(expected: []const u8, written: Error!void, out: *Writer.Allocating) !void {
    try written;
    try testing.expectEqualStrings(expected, out.written());
    out.clearRetainingCapacity();
}

test "requests write what the protocol documents" {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const w = &out.writer;
    // "text/plain" is dGV4dC9wbGFpbg==, "." is Lg==, "text/html image/png"
    // is dGV4dC9odG1sIGltYWdlL3BuZw==, "pass" cGFzcw== and "me" bWU=.
    try expectWritten("\x1b]5522;type=read;dGV4dC9wbGFpbg==\x1b\\", request(w, &.{"text/plain"}, .{}), &out);
    try expectWritten("\x1b]5522;type=read;Lg==\x1b\\", requestTypes(w, .{}), &out);
    try expectWritten(
        "\x1b]5522;type=read:loc=primary:id=r1:pw=cGFzcw==:name=bWU=;dGV4dC9odG1sIGltYWdlL3BuZw==\x1b\\",
        request(w, &.{ "text/html", "image/png" }, .{ .primary = true, .id = "r1", .grant = .{ .password = "pass", .name = "me" } }),
        &out,
    );
}

test "a write begins, gives each type and its aliases, and ends" {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    // "UTF8_STRING" is VVRGOF9TVFJJTkc= and "a/b" YS9i.
    try expectWritten(
        "\x1b]5522;type=write:loc=primary:id=w\x1b\\" ++
            "\x1b]5522;type=wdata:id=w:mime=dGV4dC9wbGFpbg==;aGk=\x1b\\" ++
            "\x1b]5522;type=walias:id=w:mime=dGV4dC9wbGFpbg==;VVRGOF9TVFJJTkc=\x1b\\" ++
            "\x1b]5522;type=wdata:id=w:mime=YS9i\x1b\\" ++
            "\x1b]5522;type=wdata:id=w\x1b\\",
        write(&out.writer, &.{
            .{ .type = "text/plain", .data = "hi", .aliases = &.{"UTF8_STRING"} },
            .{ .type = "a/b", .data = "" },
        }, .{ .primary = true, .id = "w" }),
        &out,
    );
    try expectWritten("\x1b]5522;type=write\x1b\\\x1b]5522;type=wdata\x1b\\", write(&out.writer, &.{}, .{}), &out);
}

test "a bad identifier and a bad type are refused before anything is written" {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const w = &out.writer;
    try testing.expectError(error.InvalidIdentifier, request(w, &.{"a/b"}, .{ .id = "a:b" }));
    try testing.expectError(error.InvalidIdentifier, requestTypes(w, .{ .id = " " }));
    try testing.expectError(error.InvalidIdentifier, write(w, &.{}, .{ .id = "\x1b" }));
    for ([_][]const u8{ "", ".", "a b", "a\n", "caf\u{e9}", "\x7f" }) |bad| {
        try testing.expectError(error.InvalidType, request(w, &.{ "a/b", bad }, .{}));
        try testing.expectError(error.InvalidType, write(w, &.{.{ .type = bad, .data = "x" }}, .{}));
        try testing.expectError(error.InvalidType, write(w, &.{.{ .type = "a/b", .data = "x", .aliases = &.{bad} }}, .{}));
    }
    try testing.expectEqualStrings("", out.written());
}

test "long data goes in packets within the protocol's bound and is whole" {
    const framing = @import("framing.zig");
    var plain: [2 * chunk_bytes + 5]u8 = undefined;
    for (&plain, 0..) |*b, i| b.* = @truncate(i *% 193);
    for ([_]usize{ 1, chunk_bytes - 1, chunk_bytes, chunk_bytes + 1, plain.len }) |len| {
        var out: Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try write(&out.writer, &.{.{ .type = "a/b", .data = plain[0..len] }}, .{});
        var got: std.ArrayList(u8) = .empty;
        defer got.deinit(testing.allocator);
        var decoder: Decoder = .{};
        var rest: []const u8 = out.written();
        while (rest.len != 0) {
            const string = framing.parseControlString(rest).?;
            const packet = metadata.Packet.parse(rest[0..string.len.raw()], "5522").?;
            rest = rest[string.len.raw()..];
            var buffer: [4096]u8 = undefined;
            const piece = try decoder.decode(packet.payload(), buffer[0..Decoder.maxLen(packet.payload().len)]);
            try got.appendSlice(testing.allocator, piece);
        }
        try testing.expect(decoder.isWhole());
        try testing.expectEqualSlices(u8, plain[0..len], got.items);
    }
}

test "a paste announces its types with a password that is good once" {
    // "text/plain image/png\n" is dGV4dC9wbGFpbiBpbWFnZS9wbmcK and "once"
    // is b25jZQ==.
    const packets = [_][]const u8{
        "\x1b]5522;type=read:status=OK:loc=primary:pw=b25jZQ==\x1b\\",
        "\x1b]5522;type=read:status=DATA:mime=Lg==:pw=b25jZQ==;dGV4dC9wbGFpbiBpbWFnZS9wbmcK\x1b\\",
        "\x1b]5522;type=read:status=DONE:pw=b25jZQ==\x1b\\",
    };
    var buffer: [64]u8 = undefined;
    const first = parse(packets[0]).?;
    try testing.expectEqual(Report.Status.ok, first.status);
    try testing.expectEqual(Report.Operation.read, first.operation);
    try testing.expect(first.isPrimary() and !first.isListing() and first.id() == null);
    const password = try first.password(buffer[0..first.passwordLen()]);
    try testing.expectEqualStrings("once", password);
    // "Paste event" is UGFzdGUgZXZlbnQ=.
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try expectWritten(
        "\x1b]5522;type=read:loc=primary:pw=b25jZQ==:name=UGFzdGUgZXZlbnQ=;aW1hZ2UvcG5n\x1b\\",
        request(&out.writer, &.{"image/png"}, .{ .primary = first.isPrimary(), .grant = .{ .password = password, .name = Options.Grant.paste_name } }),
        &out,
    );
    try testing.expectEqualStrings("", first.data());

    const list = parse(packets[1]).?;
    try testing.expectEqual(Report.Status.data, list.status);
    try testing.expect(list.isListing() and !list.isPrimary());
    var decoder: Decoder = .{};
    var types = listed(try decoder.decode(list.data(), &buffer));
    try testing.expectEqualStrings("text/plain", types.next().?);
    try testing.expectEqualStrings("image/png", types.next().?);
    try testing.expect(types.next() == null);
    try testing.expectEqual(Report.Status.done, parse(packets[2]).?.status);
}

test "data, its type and every status are read" {
    const some = parse("\x1b]5522;type=read:status=DATA:id=r1:mime=dGV4dC9wbGFpbg==;aGk=\x07").?;
    var buffer: [16]u8 = undefined;
    try testing.expectEqualStrings("r1", some.id().?);
    try testing.expectEqualStrings("text/plain", try some.typeInto(buffer[0..some.typeLen()]));
    try testing.expectError(error.NoSpaceLeft, some.typeInto(buffer[0..3]));
    try testing.expectEqualStrings("aGk=", some.data());
    const cases = [_]struct { name: []const u8, status: Report.Status }{
        .{ .name = "OK", .status = .ok },
        .{ .name = "DATA", .status = .data },
        .{ .name = "DONE", .status = .done },
        .{ .name = "EPERM", .status = .denied },
        .{ .name = "EBUSY", .status = .busy },
        .{ .name = "ENOSYS", .status = .unsupported },
        .{ .name = "EIO", .status = .failed },
        .{ .name = "EINVAL", .status = .invalid },
        .{ .name = "EFBIG", .status = .too_big },
        .{ .name = "ENEW", .status = .other },
    };
    for (cases) |case| {
        var bytes: [64]u8 = undefined;
        const report = parse(try std.fmt.bufPrint(&bytes, "\x1b]5522;type=write:status={s}\x1b\\", .{case.name})).?;
        try testing.expectEqual(case.status, report.status);
        try testing.expectEqual(Report.Operation.write, report.operation);
    }
}

test "what is no answer is null" {
    for ([_][]const u8{
        "\x1b]5522;\x1b\\",
        "\x1b]5522;type=read;Lg==\x1b\\",
        "\x1b]5522;type=write\x1b\\",
        "\x1b]5522;type=wdata:status=OK\x1b\\",
        "\x1b]5522;status=OK\x1b\\",
        "\x1b]5522;type=read:status=OK:id=a b\x1b\\",
        "\x1b]5522;type=read:status=DATA:mime=Lg=\x1b\\",
        "\x1b]5522;type=read:status=OK:pw=*\x1b\\",
        "\x1b]5522;type=read:status=OK:x\x1b\\",
        "\x1b]5522;type=read:status=OK",
        "\x1b]52;c;aGk=\x1b\\",
    }) |bytes| try testing.expect(parse(bytes) == null);
}

test "fuzz reading an answer: any bytes are one or null, and every part of one can be asked for" {
    const fuzz = @import("shakedown");
    const examples = [_][]const u8{
        "\x1b]5522;type=read:status=OK:loc=primary:pw=b25jZQ==\x1b\\",
        "\x1b]5522;type=read:status=DATA:id=r1:mime=dGV4dC9wbGFpbg==;aGk=\x1b\\",
        "\x1b]5522;type=write:status=EPERM\x1b\\",
    };
    const property = struct {
        fn holds(bytes: []const u8) !void {
            const report = parse(bytes) orelse return;
            var buffer: [128]u8 = undefined;
            _ = try report.typeInto(buffer[0..report.typeLen()]);
            _ = try report.password(buffer[0..report.passwordLen()]);
            var decoder: Decoder = .{};
            const data = decoder.decode(report.data(), &buffer) catch return;
            var types = listed(data);
            while (types.next()) |one| try testing.expect(one.len != 0);
        }

        fn body(_: void, case: *fuzz.Case) !void {
            var input: [128]u8 = undefined;
            try holds(fuzz.gen.mutated(case.source, &input, &examples));
        }
    };
    for (examples) |example| try property.holds(example);
    try fuzz.check(testing.allocator, {}, property.body, .{});
}
