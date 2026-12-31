//! What a program is doing, for the terminal to keep: the Program Status
//! Protocol, OSC 7501
//! (https://www.superlogical.com/rex/docs/build/program-status).
//!
//! A program says that it works, has finished, failed or waits for the user,
//! and what for; the terminal keeps the last word and shows it where it likes,
//! on a tab or in a list of sessions. `progress` says how far along a program
//! is and no more, and a notice is an event that is over once shown.
//!
//! Each report replaces the one before it whole: what it leaves out is gone.
//! A program with several pieces of work gives each an identifier.
//!
//! What this file will never hold: the reports that stand. There is no way to
//! read them back from the terminal either.

const std = @import("std");
const base64 = @import("base64.zig");
const metadata = @import("metadata.zig");
const seq = @import("seq.zig");
const strings = @import("strings.zig");

const Writer = std.Io.Writer;

/// The most bytes of a `Status.title`. A terminal drops a report past a limit.
pub const title_max = 192;
/// The most bytes of a `Status.message`.
pub const message_max = 2048;
/// The most bytes of a `Status.id`, its slashes included.
pub const id_max = 128;
/// The most parts of a `Status.id`.
pub const depth_max = 8;
/// The most bytes of a `Status.app` and of each part of a `Status.id`.
pub const name_max = 32;

/// Why a report was not written. Nothing has gone out but for `WriteFailed`.
pub const Error = strings.TextError || error{
    /// An `id` or an `app` holds more than letters, digits, `-`, `_`, `+` and
    /// `.`, has an empty part, or is past its limit.
    InvalidIdentifier,
    /// A title or a message is past its limit.
    TextTooLong,
};

/// What a blocked program waits for.
pub const Need = enum {
    /// Approval to do something.
    permission,
    /// An answer the user must type.
    question,
    /// A login, a token or another credential.
    auth,
};

/// What a program is doing.
///
/// `working` and `blocked` end with the process or at the next prompt of the
/// shell. `done` and `failed` stay until the user has seen them, so a program
/// that ends with its work reports one of them last.
pub const State = union(enum) {
    /// At rest until the user's next instruction, after an interrupt too.
    idle,
    /// At work, and how far along in percent, null where that is not known.
    /// Past 100 is written as 100.
    working: ?u8,
    /// Finished a piece of work, whose result is there to look at.
    done,
    /// Held up until the user does something.
    blocked: Blocked,
    /// Failed, and stopped. The protocol calls it `error`.
    failed,

    /// What holds a program up.
    pub const Blocked = struct {
        /// What it waits for, null for something else, which the message says.
        need: ?Need = null,
        /// How far along it was, as in `working`.
        percent: ?u8 = null,
    };
};

/// A report, as `report` writes it.
pub const Status = struct {
    /// What the program is doing.
    state: State,
    /// Which piece of work this is about, null for the program itself. Parts
    /// are separated by `/`, a child behind its parent: `build/test`.
    id: ?[]const u8 = null,
    /// The program's name for machines, such as `cargo`: to group by and to
    /// find an icon. A piece of work without one has its parent's. Empty for
    /// none.
    app: []const u8 = "",
    /// A short label, for a program with several pieces of work. Its own is
    /// the window's title.
    title: []const u8 = "",
    /// One line: what it does, waits for or has finished.
    message: []const u8 = "",
};

/// Tells the terminal what the program, or a piece of its work, is doing:
/// `OSC 7501 ; state=...:key=value ST`.
///
/// Texts go out in base64 and are single lines: a control in one is refused.
/// A terminal that does not know the protocol passes the report over.
pub fn report(w: *Writer, status: Status) Error!void {
    if (status.id) |id| try checkId(id);
    if (status.app.len != 0 and !isName(status.app)) return error.InvalidIdentifier;
    if (status.title.len > title_max or status.message.len > message_max) return error.TextTooLong;
    try strings.checkText(status.title);
    try strings.checkText(status.message);

    try w.writeAll(seq.osc ++ "7501;state=");
    const percent: ?u8 = switch (status.state) {
        .idle, .done => none: {
            try w.writeAll(@tagName(status.state));
            break :none null;
        },
        .failed => none: {
            try w.writeAll("error");
            break :none null;
        },
        .working => |percent| some: {
            try w.writeAll("working");
            break :some percent;
        },
        .blocked => |blocked| some: {
            try w.writeAll("blocked");
            if (blocked.need) |need| {
                try w.writeAll(":kind=");
                try w.writeAll(@tagName(need));
            }
            break :some blocked.percent;
        },
    };
    if (status.id) |id| {
        try w.writeAll(":id=");
        try w.writeAll(id);
    }
    if (status.app.len != 0) {
        try w.writeAll(":app=");
        try w.writeAll(status.app);
    }
    if (status.title.len != 0) {
        try w.writeAll(":title=");
        try base64.write(w, status.title);
    }
    if (percent) |p| {
        try w.writeAll(":progress=");
        try seq.writeInt(w, @min(p, 100));
    }
    if (status.message.len != 0) {
        try w.writeAll(":msg=");
        try base64.write(w, status.message);
    }
    try w.writeAll(seq.st);
}

/// Takes back the report about `id` and those about its parts, or with null
/// every report on this terminal, another program's included:
/// `OSC 7501 ; state=clear:id=id ST`.
pub fn clear(w: *Writer, id: ?[]const u8) Error!void {
    if (id) |i| try checkId(i);
    try w.writeAll(seq.osc ++ "7501;state=clear");
    if (id) |i| {
        try w.writeAll(":id=");
        try w.writeAll(i);
    }
    try w.writeAll(seq.st);
}

/// Asks whether the terminal keeps reports: `OSC 7501 ; ? ST`. A report may be
/// written without asking. A terminal that does not know the protocol stays
/// silent, so `queryDeviceAttributes` written behind it says when to stop
/// waiting.
pub fn query(w: *Writer) Writer.Error!void {
    try w.writeAll(seq.osc ++ "7501;?" ++ seq.st);
}

/// What of the protocol a terminal does. One it does not name drops the whole
/// report if it is a state, and is as if absent if it is a need.
pub const Support = struct {
    /// The states it keeps.
    states: std.EnumSet(std.meta.Tag(State)) = .full,
    /// What it can be told a program waits for.
    needs: std.EnumSet(Need) = .full,
};

/// Reads the terminal's answer to `query`. Null for anything else, a report
/// included. What the answer leaves out is all there is in the protocol's
/// first revision, and a name this package does not know is passed over.
pub fn parse(bytes: []const u8) ?Support {
    const prefix = seq.osc ++ "7501;";
    if (!std.mem.startsWith(u8, bytes, prefix)) return null;
    const body = seq.stripStringTerminator(bytes[prefix.len..]) orelse return null;
    if (strings.hasControl(body)) return null;
    var fields = std.mem.splitScalar(u8, body, ':');
    if (!std.mem.eql(u8, trimmed(fields.first()), "?")) return null;
    var support: Support = .{};
    while (fields.next()) |field| {
        const equals = std.mem.findScalar(u8, field, '=') orelse continue;
        const key = trimmed(field[0..equals]);
        const names = trimmed(field[equals + 1 ..]);
        if (std.mem.eql(u8, key, "states")) support.states = named(std.meta.Tag(State), names);
        if (std.mem.eql(u8, key, "kinds")) support.needs = named(Need, names);
    }
    return support;
}

fn trimmed(text: []const u8) []const u8 {
    return std.mem.trim(u8, text, " ");
}

/// The members of `E` a comma-separated list names, by the protocol's names.
fn named(comptime E: type, list: []const u8) std.EnumSet(E) {
    var set: std.EnumSet(E) = .empty;
    var names = std.mem.splitScalar(u8, list, ',');
    while (names.next()) |name| for (std.enums.values(E)) |value| {
        const spelled = if (E != Need and value == .failed) "error" else @tagName(value);
        if (std.mem.eql(u8, trimmed(name), spelled)) set.insert(value);
    };
    return set;
}

fn isName(text: []const u8) bool {
    return text.len <= name_max and metadata.isIdentifier(text);
}

fn checkId(id: []const u8) error{InvalidIdentifier}!void {
    if (id.len > id_max) return error.InvalidIdentifier;
    var parts = std.mem.splitScalar(u8, id, '/');
    var depth: usize = 0;
    while (parts.next()) |part| {
        depth += 1;
        if (depth > depth_max or !isName(part)) return error.InvalidIdentifier;
    }
}

const testing = std.testing;

fn expectReport(expected: []const u8, status: Status) !void {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try report(&out.writer, status);
    try testing.expectEqualStrings(expected, out.written());
}

test "the protocol's own examples are written as it writes them" {
    try expectReport("\x1b]7501;state=blocked:kind=permission:app=terraform:msg=QXBwbHkgMyB0byBhZGQsIDEgdG8gY2hhbmdlLCAwIHRvIGRlc3Ryb3k/\x1b\\", .{
        .state = .{ .blocked = .{ .need = .permission } },
        .app = "terraform",
        .message = "Apply 3 to add, 1 to change, 0 to destroy?",
    });
    try expectReport("\x1b]7501;state=blocked:kind=auth:app=brew:msg=UGFzc3dvcmQgcmVxdWlyZWQgdG8gaW5zdGFsbCB1cGRhdGVz\x1b\\", .{
        .state = .{ .blocked = .{ .need = .auth } },
        .app = "brew",
        .message = "Password required to install updates",
    });
    try expectReport("\x1b]7501;state=working:id=us-east:title=VVMgRWFzdA==:progress=40:msg=UHVzaGluZyBpbWFnZQ==\x1b\\", .{
        .state = .{ .working = 40 },
        .id = "us-east",
        .title = "US East",
        .message = "Pushing image",
    });
    try expectReport("\x1b]7501;state=done:app=brew:msg=VXBncmFkZWQgMTIgcGFja2FnZXM=\x1b\\", .{
        .state = .done,
        .app = "brew",
        .message = "Upgraded 12 packages",
    });
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try clear(&out.writer, "us-east");
    try clear(&out.writer, null);
    try query(&out.writer);
    try testing.expectEqualStrings("\x1b]7501;state=clear:id=us-east\x1b\\\x1b]7501;state=clear\x1b\\\x1b]7501;?\x1b\\", out.written());
}

test "a state alone, and a percentage at most 100" {
    try expectReport("\x1b]7501;state=idle\x1b\\", .{ .state = .idle });
    try expectReport("\x1b]7501;state=error\x1b\\", .{ .state = .failed });
    try expectReport("\x1b]7501;state=working\x1b\\", .{ .state = .{ .working = null } });
    try expectReport("\x1b]7501;state=working:progress=0\x1b\\", .{ .state = .{ .working = 0 } });
    try expectReport("\x1b]7501;state=blocked:kind=question:id=a/b:progress=100\x1b\\", .{
        .state = .{ .blocked = .{ .need = .question, .percent = 255 } },
        .id = "a/b",
    });
    try expectReport("\x1b]7501;state=blocked\x1b\\", .{ .state = .{ .blocked = .{} } });
}

test "what a terminal would drop is refused before anything is written" {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const w = &out.writer;
    const long: [message_max + 1]u8 = @splat('a');
    for ([_][]const u8{ "", "/", "a/", "/a", "a//b", "a b", "a:b", "caf\u{e9}", long[0 .. name_max + 1], "a/b/c/d/e/f/g/h/i" }) |id| {
        try testing.expectError(error.InvalidIdentifier, report(w, .{ .state = .idle, .id = id }));
        try testing.expectError(error.InvalidIdentifier, clear(w, id));
    }
    for ([_][]const u8{ "a/b", "a b", "\x1b", long[0 .. name_max + 1] }) |app| {
        try testing.expectError(error.InvalidIdentifier, report(w, .{ .state = .idle, .app = app }));
    }
    for ([_][]const u8{ "a\nb", "\x1b\\", "\x07", "a\u{9c}" }) |text| {
        try testing.expectError(error.ControlInText, report(w, .{ .state = .idle, .title = text }));
        try testing.expectError(error.ControlInText, report(w, .{ .state = .idle, .message = text }));
    }
    try testing.expectError(error.TextTooLong, report(w, .{ .state = .idle, .title = long[0 .. title_max + 1] }));
    try testing.expectError(error.TextTooLong, report(w, .{ .state = .idle, .message = &long }));
    try testing.expectEqualStrings("", out.written());
}

test "the longest report is within the protocol's limit for one" {
    const part: [name_max]u8 = @splat('a');
    const text: [message_max]u8 = @splat('a');
    // Four parts of 32 would be 131 bytes with their slashes.
    const id = part ++ "/" ++ part ++ "/" ++ part ++ "/" ++ part[0..29];
    try testing.expectEqual(id_max, id.len);
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try report(&out.writer, .{
        .state = .{ .blocked = .{ .need = .permission, .percent = 100 } },
        .id = id,
        .app = &part,
        .title = text[0..title_max],
        .message = &text,
    });
    try testing.expect(out.written().len < 3300);
}

test "the answer says which states and needs a terminal knows" {
    const whole = parse("\x1b]7501;?:states=idle,working,done,blocked,error:kinds=permission,question,auth\x1b\\").?;
    try testing.expectEqual(Support{}, whole);
    try testing.expectEqual(Support{}, parse("\x1b]7501;?\x07").?);
    // As the protocol's page sets it, with spaces, a state and a pair of a
    // later revision, and one that is no pair.
    const some = parse("\x1b]7501;? : states = idle, working,paused,error : icons=x : odd : kinds= \x1b\\").?;
    try testing.expect(some.states.contains(.idle) and some.states.contains(.working) and some.states.contains(.failed));
    try testing.expect(!some.states.contains(.done) and !some.states.contains(.blocked));
    try testing.expectEqual(0, some.needs.count());
    for ([_][]const u8{ "", "\x1b]7501;?", "\x1b]7501;\x07", "\x1b]7501;??\x07", "\x1b]7501;state=idle\x07", "\x1b]75010;?\x07", "\x1b]7501;?\n\x07", "\x1b]7501;?\x07x" }) |bytes| {
        try testing.expectEqual(null, parse(bytes));
    }
}
