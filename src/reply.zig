//! A terminal's answers, read.
//!
//! Every question in this package has a parser for its answer, and the
//! answer arrives on the input stream among the keys. `KeyParser` frames it
//! and, rather than hand the bytes back for the program to try parser after
//! parser on, reads it here: an `Event.reply` is the answer as a value. A
//! sequence that answers nothing this package asks stays `Event.unhandled`.
//!
//! Each shape of answer is told from the others by its introducer, its
//! private marker, its intermediate and its final byte, so a sequence reads
//! as at most one of them and the order the parsers are tried in decides
//! nothing. The one exception is `CSI > 100 SP q`, which says that no extra
//! cursors are set and is spelled like a list of supported operations
//! holding 100 alone. It is read as the first: a terminal that can list its
//! cursors has a cursor to draw, and says so in the same list.
//!
//! What a reply carries borrows from the bytes it was read from, where it
//! carries bytes at all: the terminal's name, a capability's value, a
//! clipboard's contents, a graphics message, a notice's report. Everything
//! else is a value.

const std = @import("std");

const clipboard = @import("clipboard.zig");
const cursor = @import("cursor.zig");
const device = @import("device.zig");
const graphics = @import("graphics.zig");
const framing = @import("framing.zig");
const mode = @import("mode.zig");
const multicursor = @import("multicursor.zig");
const notices = @import("notice.zig");
const program_statuses = @import("program_status.zig");
const query = @import("query.zig");
const sixels = @import("sixel.zig");
const tcap = @import("tcap.zig");
const typed_clipboards = @import("typed_clipboard.zig");

/// An answer the terminal sent, read.
pub const Reply = union(enum) {
    /// Whether a mode is set, reset, permanent or unknown (DECRPM), the
    /// answer to `queryMode`.
    mode: query.ModeReport,
    /// What the terminal claims to implement (DA1).
    device_attributes: device.DeviceAttributes,
    /// Which terminal family and version (DA2).
    secondary_device_attributes: device.SecondaryDeviceAttributes,
    /// What the terminal calls itself (XTVERSION). Borrowed.
    version: []const u8,
    /// The kitty keyboard flags in effect.
    kitty_keyboard: mode.KittyFlags,
    /// What a `modifyOtherKeys`-style resource is set to.
    modify_keys: device.ModifyKeysReport,
    /// One of the terminal's colours: foreground, background, cursor
    /// (OSC 10, 11, 12).
    color: device.ColorReport,
    /// One palette entry (OSC 4).
    palette: device.PaletteReport,
    /// A size: the text area or the screen in cells or pixels, or one cell
    /// in pixels (`CSI 4`, `5`, `6`, `8`, `9 ; height ; width t`).
    window_size: device.WindowSize,
    /// How many colour registers a sixel image may use, or how big it may
    /// be (XTSMGRAPHICS).
    sixel_graphics: sixels.SixelGraphicsReport,
    /// What the terminal said about a graphics command. Its message is
    /// borrowed; whether it was accepted is `ok()`.
    graphics: graphics.Response,
    /// Where the cursor is (CPR).
    cursor_position: cursor.Position,
    /// Where the cursor is, with its page (DECXCPR).
    extended_cursor_position: query.ExtendedCursorPosition,
    /// A capability's value, or that the terminal does not know it
    /// (XTGETTCAP). Borrowed.
    capability: tcap.CapabilityReply,
    /// The clipboard's contents (OSC 52). Borrowed.
    clipboard: clipboard.ClipboardReply,
    /// What the terminal can do with extra cursors.
    extra_cursor_support: multicursor.ExtraCursorSupport,
    /// Where the extra cursors are.
    extra_cursors: multicursor.ExtraCursorReport,
    /// What colours the extra cursors are drawn in.
    extra_cursor_colors: multicursor.ExtraCursorColors,
    /// What became of a notice, or what the terminal can do with one
    /// (OSC 99). Borrowed.
    notice: notices.Report,
    /// One packet of what the terminal answers about the clipboard by type,
    /// or announces of a paste (OSC 5522). Borrowed.
    typed_clipboard: typed_clipboards.Report,
    /// Which states and needs of a program the terminal keeps (OSC 7501).
    program_status: program_statuses.Support,

    /// Bytes needed to keep this reply independently of its input buffer.
    pub fn copySize(reply: Reply) framing.ByteCount {
        return framing.ByteCount.fromRaw(reply.borrowed().len);
    }

    /// `copy`'s `out` is shorter than `copySize` says the reply needs.
    pub const CopyError = error{NoSpaceLeft};

    /// Copies every borrowed byte into caller-owned `out`. The returned
    /// reply remains valid until `out` is changed or freed, independently
    /// of the parser. No allocation. `NoSpaceLeft` leaves `out` unchanged.
    /// Replies holding only values need no storage.
    pub fn copy(reply: Reply, out: []u8) CopyError!Reply {
        const bytes = reply.borrowed();
        if (out.len < bytes.len) return error.NoSpaceLeft;
        @memmove(out[0..bytes.len], bytes);
        const kept = out[0..bytes.len];
        var result = reply;
        switch (result) {
            .version => result.version = kept,
            .graphics => |*r| r.message = kept,
            .capability => |*r| r.entries = kept,
            .clipboard => |*r| r.data = kept,
            .extra_cursors => |*r| r.blocks = kept,
            .notice => |*r| r.packet.body = kept,
            .typed_clipboard => |*r| r.packet.body = kept,
            else => {},
        }
        return result;
    }

    fn borrowed(reply: Reply) []const u8 {
        return switch (reply) {
            .version => |r| r,
            .graphics => |r| r.message,
            .capability => |r| r.entries,
            .clipboard => |r| r.data,
            .extra_cursors => |r| r.blocks,
            .notice => |r| r.packet.body,
            .typed_clipboard => |r| r.packet.body,
            else => "",
        };
    }

    /// Reads one whole sequence as the answer it is, or null for a sequence
    /// that answers nothing this package asks. `bytes` must be exactly the
    /// sequence, with nothing before or after it.
    pub fn parse(bytes: []const u8) ?Reply {
        if (query.parseModeReply(bytes)) |r| return .{ .mode = r };
        if (device.parseDeviceAttributes(bytes)) |r| return .{ .device_attributes = r };
        if (device.parseSecondaryDeviceAttributes(bytes)) |r| return .{ .secondary_device_attributes = r };
        if (device.parseVersion(bytes)) |r| return .{ .version = r };
        if (device.parseKittyKeyboardReply(bytes)) |r| return .{ .kitty_keyboard = r };
        if (device.parseModifyKeysReply(bytes)) |r| return .{ .modify_keys = r };
        if (device.parseColorReply(bytes)) |r| return .{ .color = r };
        if (device.parsePaletteReply(bytes)) |r| return .{ .palette = r };
        if (device.parseWindowSize(bytes)) |r| return .{ .window_size = r };
        if (sixels.parseSixelGraphics(bytes)) |r| return .{ .sixel_graphics = r };
        if (graphics.parse(bytes)) |r| return .{ .graphics = r };
        if (query.parseCursorPosition(bytes)) |r| return .{ .cursor_position = r };
        if (query.parseExtendedCursorPosition(bytes)) |r| return .{ .extended_cursor_position = r };
        if (tcap.parseCapabilityReply(bytes)) |r| return .{ .capability = r };
        if (clipboard.parseClipboardReply(bytes)) |r| return .{ .clipboard = r };
        if (notices.parse(bytes)) |r| return .{ .notice = r };
        if (typed_clipboards.parse(bytes)) |r| return .{ .typed_clipboard = r };
        if (program_statuses.parse(bytes)) |r| return .{ .program_status = r };
        // Before the support reply, which `CSI > 100 SP q` is spelled like.
        if (multicursor.parseExtraCursors(bytes)) |r| return .{ .extra_cursors = r };
        if (multicursor.parseExtraCursorSupport(bytes)) |r| return .{ .extra_cursor_support = r };
        if (multicursor.parseExtraCursorColors(bytes)) |r| return .{ .extra_cursor_colors = r };
        return null;
    }
};

const testing = std.testing;

test "every answer this package asks for reads as the one reply it is" {
    const cases = [_]struct { bytes: []const u8, tag: std.meta.Tag(Reply) }{
        .{ .bytes = "\x1b[?2026;2$y", .tag = .mode },
        .{ .bytes = "\x1b[?62;4;22c", .tag = .device_attributes },
        .{ .bytes = "\x1b[>1;4000;29c", .tag = .secondary_device_attributes },
        .{ .bytes = "\x1bP>|ghostty 1.3\x1b\\", .tag = .version },
        .{ .bytes = "\x1b[?5u", .tag = .kitty_keyboard },
        .{ .bytes = "\x1b[>4;2m", .tag = .modify_keys },
        .{ .bytes = "\x1b]11;rgb:1e1e/1e1e/2e2e\x07", .tag = .color },
        .{ .bytes = "\x1b]4;1;rgb:f3/8b/a8\x1b\\", .tag = .palette },
        .{ .bytes = "\x1b[6;20;9t", .tag = .window_size },
        .{ .bytes = "\x1b[?1;0;256S", .tag = .sixel_graphics },
        .{ .bytes = "\x1b_Gi=7;OK\x1b\\", .tag = .graphics },
        .{ .bytes = "\x1b[12;40R", .tag = .cursor_position },
        .{ .bytes = "\x1b[?12;40;1R", .tag = .extended_cursor_position },
        .{ .bytes = "\x1bP1+r5463\x1b\\", .tag = .capability },
        .{ .bytes = "\x1b]52;c;aGk=\x07", .tag = .clipboard },
        .{ .bytes = "\x1b]52;;aGk=\x07", .tag = .clipboard },
        .{ .bytes = "\x1b]99;i=n;2\x1b\\", .tag = .notice },
        .{ .bytes = "\x1b]7501;?:kinds=auth\x1b\\", .tag = .program_status },
        .{ .bytes = "\x1b]99;i=n:p=close;\x1b\\", .tag = .notice },
        .{ .bytes = "\x1b]5522;type=read:status=DONE\x1b\\", .tag = .typed_clipboard },
        .{ .bytes = "\x1b[>1;2;3;29;30;40;100;101 q", .tag = .extra_cursor_support },
        .{ .bytes = "\x1b[>1;100 q", .tag = .extra_cursor_support },
        .{ .bytes = "\x1b[> q", .tag = .extra_cursor_support },
        .{ .bytes = "\x1b[>100;29:2:3:4 q", .tag = .extra_cursors },
        .{ .bytes = "\x1b[>100 q", .tag = .extra_cursors },
        .{ .bytes = "\x1b[>101;30:0;40:1 q", .tag = .extra_cursor_colors },
    };
    for (cases) |case| {
        const got = Reply.parse(case.bytes) orelse {
            std.debug.print("not read: {f}\n", .{std.ascii.hexEscape(case.bytes, .lower)});
            return error.TestUnexpectedResult;
        };
        try testing.expectEqual(case.tag, std.meta.activeTag(got));
    }
    try testing.expectEqual(@as(u16, 2026), Reply.parse("\x1b[?2026;2$y").?.mode.mode);
    try testing.expect(Reply.parse("\x1b_Gi=7;OK\x1b\\").?.graphics.ok());
    var none = Reply.parse("\x1b[>100 q").?.extra_cursors.iterator();
    try testing.expect(none.next() == null);
}

test "a sequence that answers nothing asked is not a reply" {
    for ([_][]const u8{ "\x1b[A", "\x1b]0;title\x07", "\x1b[?997;1n", "\x1b[48;24;80;480;720t", "", "\x1b[" }) |bytes| {
        try testing.expect(Reply.parse(bytes) == null);
    }
}

test "Reply.copy keeps every borrowed arm after its source is overwritten" {
    const cases = [_][]const u8{
        "\x1bP>|ghostty 1.3\x1b\\",
        "\x1b_Gi=7;EBADPNG:bad\x1b\\",
        "\x1bP1+r5463=31;524742\x1b\\",
        "\x1b]52;c;aGk=\x07",
        "\x1b[>100;0:2:3:4 q",
        "\x1b]99;i=q:p=alive;a,b\x1b\\",
        "\x1b]5522;type=read:status=DATA:mime=YS9i;aGk=\x1b\\",
    };
    for (cases) |bytes| {
        var source: [128]u8 = undefined;
        @memcpy(source[0..bytes.len], bytes);
        const reply = Reply.parse(source[0..bytes.len]).?;
        const expected = try testing.allocator.dupe(u8, reply.borrowed());
        defer testing.allocator.free(expected);
        const storage = try testing.allocator.alloc(u8, reply.copySize().raw());
        defer testing.allocator.free(storage);
        const kept = try reply.copy(storage);
        @memset(&source, 0);
        try testing.expectEqualStrings(expected, kept.borrowed());
        if (kept == .capability) try testing.expectEqualStrings("5463", blk: {
            var it = kept.capability.iterator();
            break :blk it.next().?.name;
        });
        if (kept == .extra_cursors) {
            var it = kept.extra_cursors.iterator();
            try testing.expect(it.next() != null);
        }
    }
    var short = [_]u8{99};
    try testing.expectError(error.NoSpaceLeft, (Reply{ .version = "long" }).copy(&short));
    try testing.expectEqual(@as(u8, 99), short[0]);
    const value = Reply.parse("\x1b[?2026;2$y").?;
    try testing.expectEqual(@as(usize, 0), value.copySize().raw());
    try testing.expectEqualDeep(value, try value.copy(&.{}));
}

test "fuzz reading a reply: any sequence is one reply or none, and what it borrows lies inside it" {
    const fuzz = @import("shakedown");
    const examples = [_][]const u8{ "\x1b[?2026;2$y", "\x1b[>1;4000;29c", "\x1bP>|ghostty 1.3\x1b\\", "\x1b]4;1;rgb:f3/8b/a8\x1b\\", "\x1b_Gi=7;EBADPNG:bad\x1b\\", "\x1b]52;c;aGk=\x07", "\x1b]99;i=n;2\x1b\\", "\x1b]5522;type=read:status=DATA:mime=YS9i;aGk=\x1b\\", "\x1b]7501;?:states=idle,working\x1b\\" };
    const property = struct {
        fn holds(bytes: []const u8) !void {
            const reply = Reply.parse(bytes) orelse return;
            const borrowed = reply.borrowed();
            if (borrowed.len == 0) return;
            try testing.expect(@intFromPtr(borrowed.ptr) >= @intFromPtr(bytes.ptr));
            try testing.expect(@intFromPtr(borrowed.ptr) + borrowed.len <= @intFromPtr(bytes.ptr) + bytes.len);
        }

        fn body(_: void, case: *fuzz.Case) !void {
            var input: [96]u8 = undefined;
            try holds(fuzz.gen.mutated(case.source, &input, &examples));
        }
    };
    for (examples) |example| try property.holds(example);
    try fuzz.check(testing.allocator, {}, property.body, .{});
}
