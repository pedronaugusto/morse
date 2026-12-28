//! Desktop notices a program can follow: kitty's notification protocol,
//! OSC 99 (https://sw.kovidgoyal.net/kitty/desktop-notifications/).
//!
//! A notice has an identifier. Showing another with the same one replaces
//! it, `close` takes it back, and the terminal reports by it that the user
//! clicked the notice or a button on it. `notify` and `notify9` are for the
//! terminals that know only the older sequences, which can do none of this;
//! `query` finds out.
//!
//! Text goes out in base64, so a title or a body may hold anything, line
//! breaks included, and nothing in it is refused.
//!
//! What this file will never hold: a list of the notices that are showing.
//! `queryAlive` asks the terminal.

const std = @import("std");
const base64 = @import("base64.zig");
const metadata = @import("metadata.zig");
const seq = @import("seq.zig");
const utf8 = @import("utf8.zig");

const Writer = std.Io.Writer;

/// Why a notice was not written. Nothing has gone out for the last two.
pub const Error = Writer.Error || error{
    /// An identifier is empty or holds more than letters, digits, `-`, `_`,
    /// `+` and `.`, or a notice's is `0`.
    InvalidIdentifier,
    /// A button's label is empty or holds U+2028, which parts the labels.
    InvalidButton,
};

/// How much a notice matters, the key `u`.
pub const Urgency = enum(u2) {
    /// It can wait.
    low = 0,
    /// As any other.
    normal = 1,
    /// The user should see it now; most desktops keep it on the screen.
    critical = 2,
};

/// When the terminal shows a notice, the key `o`.
pub const When = enum {
    /// Always.
    always,
    /// Only while the window has no focus.
    unfocused,
    /// Only while the window cannot be seen or its tab is not the active one.
    invisible,
};

/// A notice, as `show` writes it. A terminal passes over what it does not
/// know, and the desktop shows as much of it as it can.
pub const Notice = struct {
    /// Which notice this is, by the program's own name for it: letters,
    /// digits, `-`, `_`, `+` and `.`. One that is showing is replaced. Not
    /// `0`, by which a terminal reports on notices that have no name.
    id: []const u8,
    /// The title. A notice without one is shown by its body.
    title: []const u8 = "",
    /// The text under the title.
    body: []const u8 = "",
    /// Labels of the buttons on it. Which was pressed is reported when
    /// `report_click` is set. Desktops show two or three at most.
    buttons: []const []const u8 = &.{},
    /// Whether a click brings the terminal's window to the front.
    focus_on_click: bool = true,
    /// Whether a click on the notice or a button is reported, as
    /// `Report.Kind.activated`.
    report_click: bool = false,
    /// Whether the terminal reports that it is gone, as
    /// `Report.Kind.closed`.
    report_close: bool = false,
    /// How much it matters.
    urgency: Urgency = .normal,
    /// When it is shown.
    when: When = .always,
    /// After how many milliseconds it goes by itself; zero for never, null
    /// for what the desktop does by default.
    expires: ?u31 = null,
    /// The name of the program, which some desktops show or group by.
    app: []const u8 = "",
    /// What kind of notice this is, for the user's own filters.
    category: []const u8 = "",
    /// Names of an icon, the best first: one of the protocol's own, such as
    /// `error`, `warn`, `info` and `question`, a program's name or an icon of
    /// the desktop's theme. The first the terminal finds is used.
    icon_names: []const []const u8 = &.{},
    /// An icon as the bytes of a PNG, JPEG or GIF, for when no name is found.
    icon: []const u8 = "",
    /// A name the terminal keeps `icon` under, of the identifier's alphabet.
    /// A later notice that gives it needs no `icon`. Empty for none.
    icon_key: []const u8 = "",
    /// The sound it comes with: `system`, `silent`, `error`, `warn`, `info`,
    /// `question` or one the desktop knows. Empty for the desktop's default.
    sound: []const u8 = "",
};

/// The most payload bytes in one packet. The protocol allows 2048 before
/// base64; this is the most that is whole groups of three.
const payload_max = 2046;

/// Parts one button's label from the next.
const button_separator = "\u{2028}";

/// Shows a notice, or replaces the one with its `id`.
///
/// Each text goes in packets of at most 2046 bytes, `OSC 99 ; i=id:... ;
/// base64 ST`, and an empty packet ends the notice: until then the terminal
/// shows nothing. No text is allocated for or copied whole.
pub fn show(w: *Writer, notice: Notice) Error!void {
    if (!metadata.isIdentifier(notice.id) or std.mem.eql(u8, notice.id, "0")) return error.InvalidIdentifier;
    if (notice.icon_key.len != 0 and !metadata.isIdentifier(notice.icon_key)) return error.InvalidIdentifier;
    for (notice.buttons) |label| {
        if (label.len == 0 or std.mem.find(u8, label, button_separator) != null) return error.InvalidButton;
    }

    // What is said once goes in a packet of its own, in front.
    if (notice.app.len + notice.category.len + notice.icon_names.len + notice.icon_key.len + notice.sound.len != 0) {
        try open(w, notice);
        try writeEncoded(w, ":f=", notice.app);
        try writeEncoded(w, ":t=", notice.category);
        for (notice.icon_names) |name| try writeEncoded(w, ":n=", name);
        if (notice.icon_key.len != 0) {
            try w.writeAll(":g=");
            try w.writeAll(notice.icon_key);
        }
        try writeEncoded(w, ":s=", notice.sound);
        try w.writeAll(":d=0;" ++ seq.st);
    }
    try writePayload(w, notice, "title", .init(&.{notice.title}, ""));
    try writePayload(w, notice, "body", .init(&.{notice.body}, ""));
    try writePayload(w, notice, "buttons", .init(notice.buttons, button_separator));
    try writePayload(w, notice, "icon", .init(&.{notice.icon}, ""));
    try open(w, notice);
    try w.writeAll(";" ++ seq.st);
}

/// Takes the notice with this identifier back: `OSC 99 ; i=id:p=close ; ST`.
pub fn close(w: *Writer, id: []const u8) Error!void {
    if (!metadata.isIdentifier(id)) return error.InvalidIdentifier;
    try w.writeAll(seq.osc ++ "99;i=");
    try w.writeAll(id);
    try w.writeAll(":p=close;" ++ seq.st);
}

/// Asks which of the program's notices are still showing, for terminals
/// that cannot report a close: `OSC 99 ; i=id:p=alive ; ST`. `id` is the
/// question's own and comes back with the answer, `Report.Kind.alive`.
pub fn queryAlive(w: *Writer, id: []const u8) Error!void {
    if (!metadata.isIdentifier(id)) return error.InvalidIdentifier;
    try w.writeAll(seq.osc ++ "99;i=");
    try w.writeAll(id);
    try w.writeAll(":p=alive;" ++ seq.st);
}

/// Asks what of the protocol the terminal does: `OSC 99 ; i=id:p=? ; ST`.
/// `id` comes back with the answer, `Report.Kind.support`. A terminal that
/// does not know the protocol stays silent, so `queryDeviceAttributes`
/// written behind it says when to stop waiting.
pub fn query(w: *Writer, id: []const u8) Error!void {
    if (!metadata.isIdentifier(id)) return error.InvalidIdentifier;
    try w.writeAll(seq.osc ++ "99;i=");
    try w.writeAll(id);
    try w.writeAll(":p=?;" ++ seq.st);
}

/// Opens a packet with everything that is said in each: a terminal joins the
/// packets of a notice, and one that takes a missing key for its default
/// then still finds what was asked for.
fn open(w: *Writer, notice: Notice) Writer.Error!void {
    try w.writeAll(seq.osc ++ "99;i=");
    try w.writeAll(notice.id);
    if (notice.report_click or !notice.focus_on_click) {
        try w.writeAll(if (notice.focus_on_click) ":a=focus" else ":a=-focus");
        if (notice.report_click) try w.writeAll(",report");
    }
    if (notice.report_close) try w.writeAll(":c=1");
    if (notice.urgency != .normal) {
        try w.writeAll(":u=");
        try seq.writeInt(w, @backingInt(notice.urgency));
    }
    if (notice.when != .always) {
        try w.writeAll(":o=");
        try w.writeAll(@tagName(notice.when));
    }
    if (notice.expires) |ms| {
        try w.writeAll(":w=");
        try seq.writeInt(w, ms);
    }
}

/// Writes a key and its value in base64, or nothing for an empty value.
fn writeEncoded(w: *Writer, comptime key: []const u8, value: []const u8) Writer.Error!void {
    if (value.len == 0) return;
    try w.writeAll(key);
    try base64.write(w, value);
}

/// Writes one kind of payload in as many packets as it takes, none for an
/// empty one. No packet ends inside a codepoint.
fn writePayload(w: *Writer, notice: Notice, comptime kind: []const u8, joined: metadata.Joined) Writer.Error!void {
    var source = joined;
    var block: [payload_max]u8 = undefined;
    var held: usize = 0;
    while (true) {
        const got = source.read(block[held..]).len;
        const last = got != block.len - held;
        const filled = held + got;
        if (filled == 0) return;
        const cut = if (last or comptime std.mem.eql(u8, kind, "icon")) filled else filled - partialTail(block[0..filled]);
        try open(w, notice);
        try w.writeAll(":d=0:e=1:p=" ++ kind ++ ";");
        try base64.write(w, block[0..cut]);
        try w.writeAll(seq.st);
        if (last) return;
        held = filled - cut;
        std.mem.copyForwards(u8, block[0..held], block[cut..filled]);
    }
}

/// How many bytes at the end of `text` begin a codepoint they do not finish.
fn partialTail(text: []const u8) usize {
    for (1..@min(4, text.len + 1)) |n| {
        const tail = text[text.len - n ..];
        if (tail[0] & 0xc0 == 0x80) continue;
        return if (tail[0] >= 0xc0 and utf8.codepoint(tail) == .partial) n else 0;
    }
    return 0;
}

/// What the terminal says about a notice.
pub const Report = struct {
    /// What happened.
    kind: Kind,
    /// Private: the packet itself, which `id`, `alive` and `supports` read.
    packet: metadata.Packet,

    /// What a report says.
    pub const Kind = union(enum) {
        /// The user clicked the notice, null, or one of its buttons, counted
        /// from one in the order `Notice.buttons` has them.
        activated: ?u32,
        /// The notice is gone.
        closed,
        /// The terminal cannot tell when the notice goes; `queryAlive` asks.
        untracked,
        /// The notices that are showing: the answer to `queryAlive`, which
        /// `alive` reads.
        alive,
        /// What the terminal does: the answer to `query`, which `supports`
        /// reads.
        support,
    };

    /// The notice's identifier, or the question's. `0` is what a terminal
    /// says for a notice that had none.
    pub fn id(report: Report) []const u8 {
        return report.packet.value("i") orelse "0";
    }

    /// The identifiers of the notices that are showing, of an answer to
    /// `queryAlive`. None for any other report.
    pub fn alive(report: Report) std.mem.TokenIterator(u8, .scalar) {
        return std.mem.tokenizeScalar(u8, if (report.kind == .alive) report.packet.payload() else "", ',');
    }

    /// Something of the protocol a terminal may do or not.
    pub const Feature = enum {
        /// `Notice.focus_on_click`.
        focus_on_click,
        /// `Notice.report_click`.
        report_click,
        /// `Notice.report_close`.
        report_close,
        /// `Notice.body`.
        body,
        /// `Notice.buttons`.
        buttons,
        /// `Notice.icon`.
        icon,
        /// `queryAlive`.
        alive,
        /// `close`.
        close,
        /// `Notice.urgency`.
        urgency,
        /// `Notice.when` other than `always`.
        when,
        /// `Notice.expires`.
        expires,
        /// `Notice.sound`.
        sound,
    };

    /// Whether the terminal says it does `feature`, in an answer to `query`.
    /// False for any other report.
    pub fn supports(report: Report, feature: Feature) bool {
        return switch (feature) {
            .focus_on_click => report.lists("a", "focus"),
            .report_click => report.lists("a", "report"),
            .report_close => report.lists("c", "1"),
            .body => report.lists("p", "body"),
            .buttons => report.lists("p", "buttons"),
            .icon => report.lists("p", "icon"),
            .alive => report.lists("p", "alive"),
            .close => report.lists("p", "close"),
            .urgency => report.lists("u", "2"),
            .when => report.lists("o", "unfocused"),
            .expires => report.lists("w", "1"),
            .sound => report.lists("s", "system"),
        };
    }

    /// Whether the terminal says it has the sound `name`, in an answer to
    /// `query`.
    pub fn supportsSound(report: Report, name: []const u8) bool {
        return report.lists("s", name);
    }

    /// Whether the list an answer to `query` gives for `key` holds `value`.
    fn lists(report: Report, key: []const u8, value: []const u8) bool {
        if (report.kind != .support) return false;
        // The answer is spelled as pairs too, in the payload.
        const pairs: metadata.Packet = .{ .body = report.packet.payload() };
        var values = std.mem.splitScalar(u8, pairs.value(key) orelse return false, ',');
        while (values.next()) |v| if (std.mem.eql(u8, v, value)) return true;
        return false;
    }
};

/// Reads what the terminal says about a notice. Null for anything else, a
/// packet `show` wrote included, except the empty one that ends a notice:
/// that one is spelled as a click is.
pub fn parse(bytes: []const u8) ?Report {
    const packet = metadata.Packet.parse(bytes, "99") orelse return null;
    if (packet.value("i")) |id| if (!metadata.isIdentifier(id)) return null;
    // Only what shows a notice says whether more of it follows.
    if (packet.value("d") != null) return null;
    const payload = packet.payload();
    const kind: Report.Kind = if (packet.value("p")) |p| kind: {
        if (std.mem.eql(u8, p, "close")) {
            if (payload.len == 0) break :kind .closed;
            break :kind if (std.mem.eql(u8, payload, "untracked")) .untracked else return null;
        }
        if (std.mem.eql(u8, p, "alive")) break :kind .alive;
        // The question has no payload; it is no answer to itself.
        if (std.mem.eql(u8, p, "?") and payload.len != 0) break :kind .support;
        return null;
    } else if (payload.len == 0) .{ .activated = null } else kind: {
        const button = seq.scanInt(u32, payload) orelse return null;
        if (button.len != payload.len or button.value == 0) return null;
        break :kind .{ .activated = button.value };
    };
    return .{ .kind = kind, .packet = packet };
}

const testing = std.testing;

fn expectShown(expected: []const u8, notice: Notice) !void {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try show(&out.writer, notice);
    try testing.expectEqualStrings(expected, out.written());
}

test "a notice is its parts and an empty packet that ends it" {
    // "Hi" is SGk= and "there" is dGhlcmU= in base64.
    try expectShown(
        "\x1b]99;i=n1:d=0:e=1:p=title;SGk=\x1b\\" ++
            "\x1b]99;i=n1:d=0:e=1:p=body;dGhlcmU=\x1b\\" ++
            "\x1b]99;i=n1;\x1b\\",
        .{ .id = "n1", .title = "Hi", .body = "there" },
    );
    try expectShown("\x1b]99;i=n1;\x1b\\", .{ .id = "n1" });
}

test "every setting is written by the key the protocol gives it" {
    // "app" is YXBw, "ci" Y2k=, "warn" d2Fybg==, "x" eA==, "silent"
    // c2lsZW50, and "a\u{2028}b" YeKAqGI=.
    const every = ":a=-focus,report:c=1:u=2:o=unfocused:w=5000";
    try expectShown(
        "\x1b]99;i=n" ++ every ++ ":f=YXBw:t=Y2k=:n=d2Fybg==:n=eA==:g=k1:s=c2lsZW50:d=0;\x1b\\" ++
            "\x1b]99;i=n" ++ every ++ ":d=0:e=1:p=title;eA==\x1b\\" ++
            "\x1b]99;i=n" ++ every ++ ":d=0:e=1:p=buttons;YeKAqGI=\x1b\\" ++
            "\x1b]99;i=n" ++ every ++ ":d=0:e=1:p=icon;eA==\x1b\\" ++
            "\x1b]99;i=n" ++ every ++ ";\x1b\\",
        .{
            .id = "n",
            .title = "x",
            .buttons = &.{ "a", "b" },
            .focus_on_click = false,
            .report_click = true,
            .report_close = true,
            .urgency = .critical,
            .when = .unfocused,
            .expires = 5000,
            .app = "app",
            .category = "ci",
            .icon_names = &.{ "warn", "x" },
            .icon = "x",
            .icon_key = "k1",
            .sound = "silent",
        },
    );
    try expectShown("\x1b]99;i=n:a=focus,report:u=0:o=invisible:w=0;\x1b\\", .{
        .id = "n",
        .report_click = true,
        .urgency = .low,
        .when = .invisible,
        .expires = 0,
    });
}

/// Reads back every packet of one kind in `written`, and holds each to the
/// protocol's bounds.
fn payloadOf(gpa: std.mem.Allocator, written: []const u8, kind: []const u8) ![]u8 {
    const framing = @import("framing.zig");
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var rest = written;
    while (rest.len != 0) {
        const string = framing.parseControlString(rest).?;
        const whole = rest[0..string.len.raw()];
        rest = rest[whole.len..];
        const packet = metadata.Packet.parse(whole, "99").?;
        if (!std.mem.eql(u8, packet.value("p") orelse "", kind)) continue;
        const data = packet.payload();
        try testing.expect(data.len <= 4096);
        try testing.expect(base64.isValid(data));
        const decoded = try out.addManyAsSlice(gpa, base64.decodedLen(data));
        _ = try base64.decode(data, decoded);
        try testing.expect(decoded.len <= 2048);
        if (!std.mem.eql(u8, kind, "icon")) try testing.expect(std.unicode.utf8ValidateSlice(decoded));
    }
    return out.toOwnedSlice(gpa);
}

test "a long text is cut between codepoints, an icon anywhere, and both arrive whole" {
    var text: [9000]u8 = undefined;
    for ([_][]const u8{ "x", "\u{e9}", "\u{4e2d}", "\u{1f600}" }) |unit| for (0..4) |shift| {
        @memset(text[0..shift], 'a');
        var n = shift;
        while (n + unit.len <= text.len) : (n += unit.len) @memcpy(text[n..][0..unit.len], unit);
        var out: Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try show(&out.writer, .{ .id = "long", .title = "t", .body = text[0..n], .icon = text[0 .. 2 * payload_max] });
        const body = try payloadOf(testing.allocator, out.written(), "body");
        defer testing.allocator.free(body);
        try testing.expectEqualStrings(text[0..n], body);
        const icon = try payloadOf(testing.allocator, out.written(), "icon");
        defer testing.allocator.free(icon);
        try testing.expectEqualStrings(text[0 .. 2 * payload_max], icon);
    };
}

test "a text that is no UTF-8 arrives as it is and ends" {
    var text: [payload_max + 3]u8 = @splat(0xf0);
    @memset(text[0..8], 0xff);
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try show(&out.writer, .{ .id = "raw", .icon = &text, .body = "\x1b\\" });
    const icon = try payloadOf(testing.allocator, out.written(), "icon");
    defer testing.allocator.free(icon);
    try testing.expectEqualSlices(u8, &text, icon);
    try show(&out.writer, .{ .id = "raw", .body = &text });
}

test "a bad identifier and a bad button are refused before anything is written" {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const w = &out.writer;
    for ([_][]const u8{ "", "a b", "a;b", "a:p=close", "\x1b" }) |id| {
        try testing.expectError(error.InvalidIdentifier, show(w, .{ .id = id }));
        try testing.expectError(error.InvalidIdentifier, close(w, id));
        try testing.expectError(error.InvalidIdentifier, queryAlive(w, id));
        try testing.expectError(error.InvalidIdentifier, query(w, id));
        if (id.len != 0) try testing.expectError(error.InvalidIdentifier, show(w, .{ .id = "a", .icon_key = id }));
    }
    try testing.expectError(error.InvalidIdentifier, show(w, .{ .id = "0" }));
    try testing.expectError(error.InvalidButton, show(w, .{ .id = "a", .buttons = &.{""} }));
    try testing.expectError(error.InvalidButton, show(w, .{ .id = "a", .buttons = &.{ "ok", "a\u{2028}b" } }));
    try testing.expectEqualStrings("", out.written());
}

test "closing and asking write what the protocol documents" {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try close(&out.writer, "n");
    try queryAlive(&out.writer, "q1");
    try query(&out.writer, "q2");
    try testing.expectEqualStrings("\x1b]99;i=n:p=close;\x1b\\\x1b]99;i=q1:p=alive;\x1b\\\x1b]99;i=q2:p=?;\x1b\\", out.written());
}

test "a click, a button and a close are read" {
    const cases = [_]struct { bytes: []const u8, id: []const u8, kind: Report.Kind }{
        .{ .bytes = "\x1b]99;i=mynotification;\x1b\\", .id = "mynotification", .kind = .{ .activated = null } },
        .{ .bytes = "\x1b]99;i=n;2\x1b\\", .id = "n", .kind = .{ .activated = 2 } },
        .{ .bytes = "\x1b]99;;\x1b\\", .id = "0", .kind = .{ .activated = null } },
        .{ .bytes = "\x1b]99;i=n:p=close;\x07", .id = "n", .kind = .closed },
        .{ .bytes = "\x1b]99;i=n:p=close;untracked\x1b\\", .id = "n", .kind = .untracked },
    };
    for (cases) |case| {
        const report = parse(case.bytes).?;
        try testing.expectEqual(case.kind, report.kind);
        try testing.expectEqualStrings(case.id, report.id());
        var ids = report.alive();
        try testing.expect(ids.next() == null);
        try testing.expect(!report.supports(.body));
    }
}

test "the notices still showing are read one by one" {
    const report = parse("\x1b]99;i=q:p=alive;a,b-1,c\x1b\\").?;
    try testing.expectEqualStrings("q", report.id());
    var ids = report.alive();
    for ([_][]const u8{ "a", "b-1", "c" }) |id| try testing.expectEqualStrings(id, ids.next().?);
    try testing.expect(ids.next() == null);
    var none = parse("\x1b]99;i=q:p=alive;\x1b\\").?.alive();
    try testing.expect(none.next() == null);
}

test "what the terminal does is read by feature" {
    const all = parse("\x1b]99;i=q:p=?;a=focus,report:c=1:o=always,unfocused,invisible:p=title,body,icon,alive,close,buttons,?:s=system,silent:u=0,1,2:w=1\x1b\\").?;
    for (std.meta.tags(Report.Feature)) |feature| try testing.expect(all.supports(feature));
    try testing.expect(all.supportsSound("silent"));
    try testing.expect(!all.supportsSound("sil"));

    const little = parse("\x1b]99;i=q:p=?;p=title,body:a=focus\x1b\\").?;
    for (std.meta.tags(Report.Feature)) |feature| {
        try testing.expectEqual(feature == .body or feature == .focus_on_click, little.supports(feature));
    }
}

test "what is no report is null" {
    for ([_][]const u8{
        "\x1b]99;i=n:p=?;\x1b\\",
        "\x1b]99;i=n;hello\x1b\\",
        "\x1b]99;i=n;0\x1b\\",
        "\x1b]99;i=n;2x\x1b\\",
        "\x1b]99;i=n;99999999999\x1b\\",
        "\x1b]99;i=n:p=title;x\x1b\\",
        "\x1b]99;i=n:c=1:f=YXBw:d=0;\x1b\\",
        "\x1b]99;i=n:p=close;what\x1b\\",
        "\x1b]99;i=a b;\x1b\\",
        "\x1b]99;i=n;",
        "\x1b]9;hello\x1b\\",
    }) |bytes| try testing.expect(parse(bytes) == null);
}

test "fuzz reading a report: any bytes are one or null, and every part of one can be asked for" {
    const fuzz = @import("shakedown");
    const examples = [_][]const u8{
        "\x1b]99;i=n;2\x1b\\",
        "\x1b]99;i=n:p=close;untracked\x1b\\",
        "\x1b]99;i=q:p=alive;a,b\x1b\\",
        "\x1b]99;i=q:p=?;a=focus,report:c=1:p=body,buttons:w=1\x1b\\",
    };
    const property = struct {
        fn holds(bytes: []const u8) !void {
            const report = parse(bytes) orelse return;
            try testing.expect(metadata.isIdentifier(report.id()));
            var ids = report.alive();
            while (ids.next()) |one| try testing.expect(one.len != 0);
            for (std.meta.tags(Report.Feature)) |feature| {
                if (report.supports(feature)) try testing.expect(report.kind == .support);
            }
        }

        fn body(_: void, case: *fuzz.Case) !void {
            var input: [128]u8 = undefined;
            try holds(fuzz.gen.mutated(case.source, &input, &examples));
        }
    };
    for (examples) |example| try property.holds(example);
    try fuzz.check(testing.allocator, {}, property.body, .{});
}
