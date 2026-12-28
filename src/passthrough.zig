//! Sequences for the terminal outside a terminal multiplexer.
//!
//! tmux and GNU screen read what a program writes and draw it themselves. A
//! sequence they do not know, a picture or a clipboard write, stops there.
//! Both pass on what a device control string holds, and `Passthrough` is the
//! writer that puts sequences into one:
//!
//! - tmux: `DCS tmux ; sequence ST`, every `ESC` of the sequence doubled, and
//!   only when the user's configuration has `allow-passthrough` on (tmux(1),
//!   "allow-passthrough"; `input_dcs_dispatch` in its input.c);
//! - screen: `DCS sequence ST`, "outputs a string directly to the host
//!   terminal without interpretation" (screen(1), "Control Sequences"). The
//!   string ends at the first `ST`, so one inside the sequence is cut in two
//!   between its bytes, and a string longer than screen keeps is cut too. In
//!   a UTF-8 window screen keeps one byte of each codepoint, its lowest
//!   (`StringChar` in its ansi.c), so only ASCII arrives as it was sent.
//!
//! What goes through is drawn by the outer terminal where its own cursor is,
//! and the multiplexer does not know of it. That suits what is no part of the
//! screen, such as a clipboard, a notice, a question or an image that is
//! stored and then shown by placeholders. It does not suit text and cursor
//! moves.
//!
//! What this file will never hold: a guess at what the program runs in. The
//! environment says (`TMUX`, `STY`), and the caller reads it.

const std = @import("std");
const aegis = @import("aegis");
const framing = @import("framing.zig");
const seq = @import("seq.zig");
const strings = @import("strings.zig");

const Writer = std.Io.Writer;

/// A program between this one and the terminal that passes sequences on.
pub const Multiplexer = enum {
    /// tmux, with `allow-passthrough` on. It then passes on what a visible
    /// pane sends, and with `all` what any pane does.
    tmux,
    /// GNU screen, which passes ASCII only.
    screen,
};

/// A writer that sends whole sequences to the terminal outside.
///
/// ```zig
/// var buffer: [4096]u8 = undefined;
/// var outside: morse.Passthrough = .init(w, &.{.tmux}, &buffer);
/// try morse.clipboardWrite(&outside.writer, .clipboard, "copied");
/// try outside.writer.flush();
/// ```
///
/// Any writer of this package writes to `writer`. A sequence is held in the
/// buffer until it is whole and then goes to the outer writer, wrapped for
/// each multiplexer on the way; with none it goes as it is. `flush` sends
/// what is held and does not flush the outer writer.
///
/// Only a whole sequence passes: a control sequence, or a control string
/// that is terminated and holds no C0 control, DEL or C1 control, and
/// through a screen only one of ASCII. For
/// anything else, text outside a sequence included, the write fails with
/// `error.WriteFailed`, `refused` says why, and nothing of it has gone out;
/// the sequences before it have. Every later write fails too.
///
/// It must not move while `writer` is in use, which points into it.
pub const Passthrough = struct {
    /// Where the sequences are written.
    writer: Writer,
    /// Why a write to `writer` failed, or null when it did not, or when the
    /// outer writer is the one that failed.
    refused: ?Refused = null,
    /// Private: where the wrapped sequences go.
    outer: *Writer,
    /// Private: the multiplexers, the nearest first, each with where it is
    /// in its string.
    layers: [depth_max]Layer = @splat(.{ .multiplexer = .tmux }),
    /// Private: how many of `layers` there are.
    depth: usize,

    /// Why nothing goes out.
    pub const Refused = enum {
        /// The bytes are no control sequence and no control string, or one
        /// with a control inside that would end it early.
        not_a_sequence,
        /// The sequence holds a character past ASCII, and one of the
        /// multiplexers is screen. It would keep one byte of it, and that of
        /// U+011B is an `ESC`.
        not_ascii,
        /// The sequence is longer than the buffer, or than `sequence_max`.
        too_long,
        /// `flush` was called in the middle of a sequence.
        unfinished,
    };

    /// The most multiplexers one inside the other. Each tmux doubles the
    /// `ESC`s of everything it carries.
    pub const depth_max = 4;

    /// The smallest buffer `init` takes.
    pub const min_buffer = 64;

    /// The longest sequence that is passed on, whatever the buffer has room
    /// for: half of the 1 MiB past which tmux drops a string (`INPUT_BUF_LIMIT`
    /// in its input.c), which leaves room for the wrapping of the layers
    /// inside. A longer image goes in pieces: `graphics.transmit` always
    /// writes it so, `itermImageMultipart` does for iTerm2's.
    pub const sequence_max: usize = 1 << 19;

    /// Private: one multiplexer, and where it is in the string it is sent.
    pub const Layer = struct {
        /// Private: which one.
        multiplexer: Multiplexer,
        /// Private: how many bytes screen's current string holds.
        used: usize = 0,
        /// Private: whether the last of them is an `ESC`.
        escaped: bool = false,
    };

    /// The most bytes of one of screen's strings. screen before 4.2 keeps 255
    /// and prints the rest as text; later ones keep 767 (`MAXSTR`).
    const screen_string_max = 255;

    /// A writer into `outer` through the multiplexers `through`, the one this
    /// program runs in first and the one the terminal runs last. A tmux in a
    /// screen is `&.{ .tmux, .screen }`.
    ///
    /// `buffer` holds one sequence at a time and must be as long as the
    /// longest: 4352 bytes for anything `graphics` writes and
    /// `typed_clipboard.parser_buffer_len` for the clipboard by type. It has
    /// at least `min_buffer` bytes, and `through` at most `depth_max` members.
    pub fn init(outer: *Writer, through: []const Multiplexer, buffer: []u8) Passthrough {
        aegis.assert.invariant(through.len <= depth_max, "through.len <= depth_max");
        aegis.assert.invariant(buffer.len >= min_buffer, "buffer.len >= min_buffer");
        var p: Passthrough = .{
            .writer = .{
                .buffer = buffer[0..@min(buffer.len, sequence_max)],
                .vtable = &.{ .drain = drain, .flush = flush, .rebase = rebase },
            },
            .outer = outer,
            .depth = through.len,
        };
        for (through, p.layers[0..through.len]) |multiplexer, *layer| layer.* = .{ .multiplexer = multiplexer };
        return p;
    }

    fn of(w: *Writer) *Passthrough {
        return @alignCast(@fieldParentPtr("writer", w)); // safe: these functions are installed only on a Passthrough's writer
    }

    fn drain(w: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
        const p = of(w);
        try p.settle(w.end);
        if (w.end == w.buffer.len) return p.refuse(.too_long);
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            const taken = p.take(bytes);
            n += taken;
            if (taken < bytes.len) return n;
        }
        const last = data[data.len - 1];
        if (last.len == 0) return n;
        for (0..splat) |_| {
            const taken = p.take(last);
            n += taken;
            if (taken < last.len) return n;
        }
        return n;
    }

    fn flush(w: *Writer) Writer.Error!void {
        const p = of(w);
        try p.settle(w.end);
        if (w.end != 0) return p.refuse(.unfinished);
    }

    fn rebase(w: *Writer, preserve: usize, capacity: usize) Writer.Error!void {
        const p = of(w);
        try p.settle(w.end -| preserve);
        if (w.buffer.len - w.end < capacity) return p.refuse(.too_long);
    }

    fn refuse(p: *Passthrough, why: Refused) error{WriteFailed} {
        p.refused = why;
        return error.WriteFailed;
    }

    /// Copies as much of `bytes` as the buffer has room for, and says how
    /// much that was.
    fn take(p: *Passthrough, bytes: []const u8) usize {
        const w = &p.writer;
        const n = @min(bytes.len, w.buffer.len - w.end);
        @memcpy(w.buffer[w.end..][0..n], bytes[0..n]);
        w.end += n;
        return n;
    }

    /// Sends the whole sequences among the first `limit` buffered bytes and
    /// moves what is left to the front.
    fn settle(p: *Passthrough, limit: usize) Writer.Error!void {
        if (p.refused != null) return error.WriteFailed;
        const w = &p.writer;
        var at: usize = 0;
        defer if (at != 0) {
            const left = w.end - at;
            @memmove(w.buffer[0..left], w.buffer[at..w.end]);
            w.end = left;
        };
        while (at < limit) {
            const sequence = switch (front(w.buffer[at..limit])) {
                .whole => |sequence| sequence,
                .partial => return,
                .no_sequence => return p.refuse(.not_a_sequence),
            };
            if (!p.carries(sequence)) return p.refuse(.not_ascii);
            try p.wrap(sequence);
            at += sequence.len;
        }
    }

    /// Whether every layer passes the bytes of `sequence` on as they are.
    fn carries(p: *const Passthrough, sequence: []const u8) bool {
        for (p.layers[0..p.depth]) |layer| {
            if (layer.multiplexer == .screen) break;
        } else return true;
        for (sequence) |b| if (!std.ascii.isAscii(b)) return false;
        return true;
    }

    /// Writes one whole sequence, wrapped for every layer.
    fn wrap(p: *Passthrough, sequence: []const u8) Writer.Error!void {
        for (p.layers[0..p.depth], 0..) |*layer, level| {
            // The opening of a layer is content of those outside it.
            try p.put(level, switch (layer.multiplexer) {
                .tmux => seq.dcs ++ "tmux;",
                .screen => seq.dcs,
            });
            layer.used = 0;
            layer.escaped = false;
        }
        try p.put(p.depth, sequence);
        var level = p.depth;
        while (level != 0) {
            level -= 1;
            try p.put(level, seq.st);
        }
    }

    /// Writes `bytes` as the content of the first `level` layers: the
    /// innermost of them spells it as its string's content, which is content
    /// of the next one out. No layer is left at level zero, and the bytes go
    /// to the outer writer. The recursion is `depth_max` deep at most.
    fn put(p: *Passthrough, level: usize, bytes: []const u8) Writer.Error!void {
        if (level == 0) return p.outer.writeAll(bytes);
        const layer = &p.layers[level - 1];
        var rest = bytes;
        switch (layer.multiplexer) {
            .tmux => while (rest.len != 0) {
                const escape = std.mem.findScalar(u8, rest, seq.esc) orelse return p.put(level - 1, rest);
                try p.put(level - 1, rest[0 .. escape + 1]);
                try p.put(level - 1, &.{seq.esc});
                rest = rest[escape + 1 ..];
            },
            .screen => while (rest.len != 0) {
                // An `ESC` that ends a string is kept by screen as its last
                // byte, so an `ST` cut behind its `ESC` arrives whole.
                if (layer.used == screen_string_max or (layer.escaped and rest[0] == '\\')) {
                    try p.put(level - 1, seq.st ++ seq.dcs);
                    layer.used = 0;
                }
                const room = @min(rest.len, screen_string_max - layer.used);
                const n = if (std.mem.find(u8, rest[0..room], seq.st)) |st| st + 1 else room;
                try p.put(level - 1, rest[0..n]);
                layer.used += n;
                layer.escaped = rest[n - 1] == seq.esc;
                rest = rest[n..];
            },
        }
    }
};

/// What stands at the front of some bytes, which are not empty.
const Front = union(enum) {
    /// A sequence that may pass, all of it.
    whole: []const u8,
    /// The start of one.
    partial,
    /// Something else.
    no_sequence,
};

fn front(bytes: []const u8) Front {
    if (bytes[0] != seq.esc) return .no_sequence;
    if (bytes.len == 1) return .partial;
    switch (bytes[1]) {
        '[' => {
            const c = framing.parseCsi(bytes) orelse return .partial;
            if (c.final == 0 or strings.hasControl(c.body)) return .no_sequence;
            return .{ .whole = bytes[0..c.len.raw()] };
        },
        ']', 'P', 'X', '^', '_' => {
            const s = framing.parseControlString(bytes) orelse return .partial;
            if (!s.terminated or strings.hasControl(s.body)) return .no_sequence;
            const whole = bytes[0..s.len.raw()];
            // xterm takes BEL for the end of an OSC alone, and reads on in
            // any other string.
            if (whole[whole.len - 1] == seq.bel and s.introducer != ']') return .no_sequence;
            return .{ .whole = whole };
        },
        else => return .no_sequence,
    }
}

const testing = std.testing;
const clipboard = @import("clipboard.zig");
const graphics = @import("graphics.zig");
const iterm = @import("iterm.zig");
const osc = @import("osc.zig");
const typed_clipboard = @import("typed_clipboard.zig");
const corpus = @import("shakedown").corpus;

/// What a multiplexer sends on for `input`, by the rules of its own parser:
/// the reading half `Passthrough` is held to. Anything it would draw or read
/// itself fails the test.
fn passedOn(gpa: std.mem.Allocator, multiplexer: Multiplexer, input: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < input.len) {
        try testing.expect(std.mem.startsWith(u8, input[i..], "\x1bP"));
        i += 2;
        var string: std.ArrayList(u8) = .empty;
        defer string.deinit(gpa);
        while (true) : (i += 1) {
            try testing.expect(i < input.len);
            // ansi.c, StringChar: a codepoint is cut to its lowest byte.
            if (multiplexer == .screen) try testing.expect(input[i] < 0x80);
            if (input[i] != 0x1b) {
                try string.append(gpa, input[i]);
                continue;
            }
            i += 1;
            try testing.expect(i < input.len);
            switch (multiplexer) {
                // input.c, dcs_escape: a `\` ends the string and any other
                // byte is kept without the ESC before it.
                .tmux => if (input[i] == '\\') break else try string.append(gpa, input[i]),
                // ansi.c, STRESC: a `\` ends it, a second ESC is kept and
                // still stands before what follows, and any other byte is
                // kept with the ESC.
                .screen => {
                    while (input[i] == 0x1b) : (i += 1) try string.append(gpa, 0x1b);
                    if (input[i] == '\\') break;
                    try string.appendSlice(gpa, &.{ 0x1b, input[i] });
                },
            }
        }
        i += 1;
        switch (multiplexer) {
            .tmux => {
                try testing.expect(std.mem.startsWith(u8, string.items, "tmux;"));
                try testing.expect(string.items.len < 1 << 20);
                try out.appendSlice(gpa, string.items["tmux;".len..]);
            },
            .screen => {
                try testing.expect(string.items.len <= 255);
                try out.appendSlice(gpa, string.items);
            },
        }
    }
    return out.toOwnedSlice(gpa);
}

/// What reaches the terminal through every one of `through`.
fn arrives(gpa: std.mem.Allocator, through: []const Multiplexer, input: []const u8) ![]u8 {
    var bytes = try gpa.dupe(u8, input);
    for (through) |multiplexer| {
        errdefer gpa.free(bytes);
        const next = try passedOn(gpa, multiplexer, bytes);
        gpa.free(bytes);
        bytes = next;
    }
    return bytes;
}

fn expectArrives(through: []const Multiplexer, sequences: []const u8, buffer: []u8) !void {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var p: Passthrough = .init(&out.writer, through, buffer);
    try p.writer.writeAll(sequences);
    try p.writer.flush();
    const got = try arrives(testing.allocator, through, out.written());
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(sequences, got);
}

test "tmux gets the sequence behind its name, with every ESC doubled" {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var buffer: [128]u8 = undefined;
    var p: Passthrough = .init(&out.writer, &.{.tmux}, &buffer);
    try clipboard.clipboardWrite(&p.writer, .clipboard, "hi");
    try testing.expectEqualStrings("", out.written());
    try p.writer.flush();
    try testing.expectEqualStrings("\x1bPtmux;\x1b\x1b]52;c;aGk=\x1b\x1b\\\x1b\\", out.written());
}

test "screen gets the sequence as it is, its ST cut between two strings" {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var buffer: [128]u8 = undefined;
    var p: Passthrough = .init(&out.writer, &.{.screen}, &buffer);
    try clipboard.clipboardWrite(&p.writer, .clipboard, "hi");
    try p.writer.flush();
    try testing.expectEqualStrings("\x1bP\x1b]52;c;aGk=\x1b\x1b\\\x1bP\\\x1b\\", out.written());
}

test "with no multiplexer a sequence goes out as it is" {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var buffer: [128]u8 = undefined;
    var p: Passthrough = .init(&out.writer, &.{}, &buffer);
    try osc.title(&p.writer, "outside");
    try p.writer.flush();
    try testing.expectEqualStrings("\x1b]2;outside\x07", out.written());
}

test "one inside another is wrapped for the farther one first" {
    // The bytes of the case above, wrapped once more by hand: each of its
    // ESCs doubled, behind a second `tmux;`.
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var buffer: [128]u8 = undefined;
    var p: Passthrough = .init(&out.writer, &.{ .tmux, .tmux }, &buffer);
    try osc.title(&p.writer, "t");
    try p.writer.flush();
    try testing.expectEqualStrings("\x1bPtmux;\x1b\x1bPtmux;\x1b\x1b\x1b\x1b]2;t\x07\x1b\x1b\\\x1b\\", out.written());
}

test "every sequence arrives whole through every nesting" {
    const nestings = [_][]const Multiplexer{
        &.{},
        &.{.tmux},
        &.{.screen},
        &.{ .tmux, .tmux },
        &.{ .tmux, .screen },
        &.{ .screen, .tmux },
        &.{ .screen, .screen },
        &.{ .screen, .tmux, .screen, .tmux },
        &.{ .tmux, .screen, .tmux, .screen },
    };
    var pixels: [4000]u8 = undefined;
    for (&pixels, 0..) |*b, i| b.* = @truncate(i *% 31);

    var sequences: Writer.Allocating = .init(testing.allocator);
    defer sequences.deinit();
    const w = &sequences.writer;
    try osc.title(w, "a title");
    try w.writeAll("\x1b[?2026$p\x1b[>q");
    try clipboard.clipboardWrite(w, .clipboard, pixels[0..700]);
    try graphics.transmit(w, .{ .image = .{ .id = graphics.ImageId.fromRaw(7) } }, &pixels);
    try iterm.itermImageMultipart(w, .{ .name = "a.png" }, &pixels, iterm.iterm_part_bytes);
    // Every place an ST can stand against the length of screen's string.
    var text: [300]u8 = @splat('x');
    for (240..260) |len| try osc.workingDirectory(w, text[0..len]);

    // The clipboard by type is wrapped too, in the buffer the documentation
    // names for it.
    try typed_clipboard.write(w, &.{.{ .type = "image/png", .data = &(pixels ++ pixels) }}, .{ .id = "w" });

    var buffer: [typed_clipboard.parser_buffer_len]u8 = undefined;
    for (nestings) |through| try expectArrives(through, sequences.written(), &buffer);
    try expectArrives(&.{ .tmux, .tmux }, "\x1b]2;caf\u{e9} \u{15b}\x07", &buffer);
}

test "text past ASCII is refused where a screen would cut it to its lowest bytes" {
    // U+011B ends in the byte of an ESC and U+015C in that of a `\`: in
    // screen's string the title would end and the rest be a clipboard write.
    const title = "\x1b]2;\u{11b}\u{15c}\u{11b}]52;c;aGk=\x07";
    for ([_][]const Multiplexer{ &.{.screen}, &.{ .tmux, .screen }, &.{ .screen, .tmux } }) |through| {
        var out: Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        var buffer: [128]u8 = undefined;
        var p: Passthrough = .init(&out.writer, through, &buffer);
        try p.writer.writeAll(title);
        try testing.expectError(error.WriteFailed, p.writer.flush());
        try testing.expectEqual(@as(?Passthrough.Refused, .not_ascii), p.refused);
        try testing.expectEqualStrings("", out.written());
    }
}

test "the longest sequence the graphics writers send fits the buffer the documentation names" {
    var out: Writer.Discarding = .init(&.{});
    var buffer: [4352]u8 = undefined;
    var p: Passthrough = .init(&out.writer, &.{.tmux}, &buffer);
    const max = std.math.maxInt(u32);
    try graphics.transmit(&p.writer, .{
        .action = .store,
        .image = .{ .id = graphics.ImageId.fromRaw(max) },
        .width = graphics.Pixels.fromRaw(max),
        .height = graphics.Pixels.fromRaw(max),
        .quiet = .silent,
    }, &@as([4 * graphics.chunk_bytes]u8, @splat(0xff)));
    try p.writer.flush();
}

test "what is no whole sequence is refused, and nothing of it goes out" {
    const cases = [_]struct { bytes: []const u8, why: Passthrough.Refused }{
        .{ .bytes = "text", .why = .not_a_sequence },
        .{ .bytes = "\x1bc", .why = .not_a_sequence }, // RIS would reset the outer terminal
        .{ .bytes = "\x1b7", .why = .not_a_sequence },
        .{ .bytes = "\x1b]2;a\x1b]2;b\x07", .why = .not_a_sequence }, // a string cut by another
        .{ .bytes = "\x1b]2;a\x18", .why = .not_a_sequence }, // cancelled
        .{ .bytes = "\x1b_Gi=7;AAAA\x07", .why = .not_a_sequence }, // a BEL ends an OSC only
        .{ .bytes = "\x1b]2;a\nb\x07", .why = .not_a_sequence }, // a C0 control
        .{ .bytes = "\x1b]2;a\x9cb\x07", .why = .not_a_sequence }, // an ST in eight bits
        .{ .bytes = "\x1b]2;a\u{9c}b\x07", .why = .not_a_sequence }, // the same in UTF-8
        .{ .bytes = "\x1b[1\n2H", .why = .not_a_sequence }, // a control inside a control sequence
        .{ .bytes = "\x1b[1 2m", .why = .not_a_sequence }, // one a terminal ignores
        .{ .bytes = "\x1b]2;a", .why = .unfinished },
        .{ .bytes = "\x1b]2;a\x1b", .why = .unfinished },
        .{ .bytes = "\x1b[12", .why = .unfinished },
        .{ .bytes = "\x1b", .why = .unfinished },
        .{ .bytes = "\x1b]2;" ++ corpus.repeat("a", 64) ++ "\x07", .why = .too_long },
    };
    for (cases) |case| {
        var out: Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        var buffer: [Passthrough.min_buffer]u8 = undefined;
        var p: Passthrough = .init(&out.writer, &.{.tmux}, &buffer);
        try osc.title(&p.writer, "ok");
        try p.writer.flush();
        const before = out.written().len;
        const failed = if (p.writer.writeAll(case.bytes)) |_| p.writer.flush() else |err| @as(Writer.Error!void, err);
        try testing.expectError(error.WriteFailed, failed);
        try testing.expectEqual(@as(?Passthrough.Refused, case.why), p.refused);
        try testing.expectEqual(before, out.written().len);
        // And it stays refused.
        try testing.expectError(error.WriteFailed, p.writer.flush());
    }
}

test "text a writer refuses leaves the way through as it was" {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var buffer: [128]u8 = undefined;
    var p: Passthrough = .init(&out.writer, &.{.tmux}, &buffer);
    try testing.expectError(error.ControlInText, osc.title(&p.writer, "a\x1b\\\x1bPtmux;evil"));
    try osc.title(&p.writer, "b");
    try p.writer.flush();
    try testing.expectEqualStrings("\x1bPtmux;\x1b\x1b]2;b\x07\x1b\\", out.written());
}

test "an outer writer with no room fails without a refusal" {
    var small: [8]u8 = undefined;
    var out: Writer = .fixed(&small);
    var buffer: [64]u8 = undefined;
    var p: Passthrough = .init(&out, &.{.tmux}, &buffer);
    try osc.title(&p.writer, "a title");
    try testing.expectError(error.WriteFailed, p.writer.flush());
    try testing.expectEqual(@as(?Passthrough.Refused, null), p.refused);
}

test "fuzz passing through: what arrives is what was written, or it was refused and nothing arrives but whole sequences" {
    const fuzz = @import("shakedown");
    const examples = [_][]const u8{
        "\x1b]52;c;aGk=\x1b\\",
        "\x1b]2;title\x07\x1b[?1u",
        "\x1b_Gi=7;AAAA\x1b\\\x1b_Gi=7;OK\x1b\\",
        "\x1bPtmux;\x1b\x1b]2;x\x07\x1b\\",
        "\x1b]2;a\x1b\\text",
    };
    const property = struct {
        fn holds(through: []const Multiplexer, input: []const u8, step: usize) !void {
            var out: Writer.Allocating = .init(testing.allocator);
            defer out.deinit();
            var buffer: [Passthrough.min_buffer]u8 = undefined;
            var p: Passthrough = .init(&out.writer, through, &buffer);
            const accepted = accepted: {
                var i: usize = 0;
                while (i < input.len) : (i += step) p.writer.writeAll(input[i..@min(i + step, input.len)]) catch break :accepted false;
                p.writer.flush() catch break :accepted false;
                break :accepted true;
            };
            const got = try arrives(testing.allocator, through, out.written());
            defer testing.allocator.free(got);
            try testing.expect(std.mem.startsWith(u8, input, got));
            if (accepted) try testing.expectEqual(input.len, got.len);
            try testing.expectEqual(accepted, p.refused == null);
            var at: usize = 0;
            while (at < got.len) at += front(got[at..]).whole.len;
        }

        fn body(_: void, case: *fuzz.Case) !void {
            var input: [96]u8 = undefined;
            var through: [Passthrough.depth_max]Multiplexer = undefined;
            for (&through) |*m| m.* = fuzz.gen.enumValue(case.source, Multiplexer);
            const depth = fuzz.gen.intRange(case.source, usize, 0, through.len);
            const step = fuzz.gen.intRange(case.source, usize, 1, 8);
            try holds(through[0..depth], fuzz.gen.mutated(case.source, &input, &examples), step);
        }
    };
    for (examples) |example| try property.holds(&.{ .tmux, .screen }, example, 3);
    try fuzz.check(testing.allocator, {}, property.body, .{});
}
