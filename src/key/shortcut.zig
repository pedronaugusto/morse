//! A key and its modifiers as the text a person writes for them: `ctrl+c`,
//! `shift+tab`, `f5`. What a table of key bindings holds and a line of help
//! shows.
//!
//! The names are the tags of `Key` and the fields of `Modifiers`, so every
//! key and modifier the kitty keyboard protocol tells apart has one, those
//! the older encodings cannot say included.
//!
//! What this file will never hold: a table of bindings. What a shortcut does
//! is the program's.

const std = @import("std");
const event = @import("event.zig");
const strings = @import("../strings.zig");
const texts = @import("../text.zig");
const utf8 = @import("../utf8.zig");

const Writer = std.Io.Writer;
const Key = event.Key;
const Modifiers = event.Modifiers;

/// A key with the modifiers to hold, and its text.
///
/// `ev.matches(s.key, s.mods)` says whether a `KeyEvent` is this one. Press,
/// repeat and release are left to the caller, as they are there.
pub const Shortcut = struct {
    /// Which key, as `KeyEvent.key` has it: the character without shift.
    key: Key,
    /// Which modifiers are held.
    mods: Modifiers = .{},

    /// Why `parse` refused a text.
    pub const ParseError = error{
        /// There is nothing in it.
        Empty,
        /// It ends behind a modifier's `+`.
        MissingKey,
        /// What stands where the key belongs is no key's name and not one
        /// character that can be seen.
        UnknownKey,
        /// A `+` follows a word that is no modifier.
        UnknownModifier,
        /// A modifier is named twice.
        RepeatedModifier,
        /// What follows `U+` is not a codepoint in four to six hex digits.
        MalformedCodepoint,
        /// A function key past what `Key.f` holds.
        OutOfRange,
    };

    /// The most bytes `format` writes: every modifier and the longest name.
    pub const max_text_len: usize = blk: {
        var len: usize = 0;
        for (modifiers) |m| len += m.name.len + 1;
        var longest: usize = "U+10FFFF".len;
        for (named) |n| longest = @max(longest, n.name.len);
        break :blk len + longest;
    };

    /// The shortcut read and written as text by a data format that honours
    /// the declaration, through `parse` and `format`. `max_len` is the
    /// longest text such a format hands to `parse`.
    pub const text_form = .{ .max_len = 128 };

    /// The shortcut an event is: its key and what was held, without the
    /// caps lock and num lock states, which `KeyEvent.matches` ignores too.
    /// For a program that asks its user to press the key to bind.
    pub fn of(ev: event.KeyEvent) Shortcut {
        var mods = ev.mods;
        mods.caps_lock = false;
        mods.num_lock = false;
        return .{ .key = ev.key, .mods = mods };
    }

    /// Reads a shortcut as a person writes it: `fromText` for a caller with
    /// no use for the place of a mistake.
    pub fn parse(text: []const u8) ParseError!Shortcut {
        return fromText(text, null);
    }

    /// Reads a shortcut as a person writes it: the modifiers in any order,
    /// each followed by `+` or `-`, then the key. Names are in either case.
    ///
    /// The modifiers are the fields of `Modifiers`: `ctrl`, `alt`, `shift`,
    /// `super`, `hyper`, `meta`, `caps_lock` and `num_lock`. `control` is
    /// read as `ctrl`, `opt` and `option` as `alt`, and `cmd`, `command`,
    /// `win` and `windows` as `super`. `meta` is the key of that name and not
    /// alt, because the kitty protocol has both.
    ///
    /// The key is one of these:
    ///
    /// - one character that can be seen: `c`, `?`, `+`, `é`. Under a modifier
    ///   other than the two locks an ASCII capital is read as its small
    ///   letter: `Ctrl+C` is the key labelled C with control, and says
    ///   nothing about shift. Alone, `C` is the typed capital;
    /// - `space`, `plus` or `minus`;
    /// - `f1`, `f12` and so on;
    /// - the name of a tag of `Key`: `page_up`, `enter`, `kp_5`,
    ///   `media_play`, `left_shift`. The words may be joined by `_`, `-`, a
    ///   space or nothing. `esc`, `return`, `del`, `ins`, `pgup`, `pgdn` and
    ///   `pgdown` are read too;
    /// - `U+200B`, a codepoint in hex, for any character at all.
    ///
    /// Whatever `format` wrote is read back as the value it was written from.
    /// On a refusal `place`, when it is given, holds the part of `text` that
    /// is at fault.
    pub fn fromText(text: []const u8, place: ?*texts.TextPlace) ParseError!Shortcut {
        texts.note(place, 0, text.len);
        if (text.len == 0) return error.Empty;
        var held: u8 = 0;
        var at: usize = 0;
        while (leading(text[at..])) |m| {
            texts.note(place, at, at + m.len);
            if (held & m.bit != 0) return error.RepeatedModifier;
            held |= m.bit;
            at += m.len + 1;
        }
        const mods: Modifiers = .fromBits(held);
        const rest = text[at..];
        texts.note(place, at, text.len);
        if (rest.len == 0) return error.MissingKey;
        if (single(rest)) |cp| {
            return .{ .key = .{ .char = if (isFolded(cp, mods)) cp + ('a' - 'A') else cp }, .mods = mods };
        }
        if (rest.len > 2 and (rest[0] == 'U' or rest[0] == 'u') and rest[1] == '+') {
            return .{ .key = .{ .char = try fromHex(rest[2..]) }, .mods = mods };
        }
        if ((rest[0] == 'f' or rest[0] == 'F') and texts.isDigits(rest[1..])) {
            return .{ .key = .{ .f = std.fmt.parseInt(u8, rest[1..], 10) catch return error.OutOfRange }, .mods = mods };
        }
        if (keyNamed(rest)) |key| return .{ .key = key, .mods = mods };
        // A word before a `+` was meant as a modifier; the rest as a key.
        if (std.mem.findScalar(u8, rest, '+')) |plus| if (plus != 0 and plus + 1 != rest.len) {
            texts.note(place, at, at + plus);
            return error.UnknownModifier;
        };
        return error.UnknownKey;
    }

    /// A shortcut known at compile time, for a default binding. Text `parse`
    /// refuses is a compile error that names why.
    pub fn literal(comptime text: []const u8) Shortcut {
        return comptime blk: {
            @setEvalBranchQuota(100_000);
            break :blk parse(text) catch |err| @compileError("not a shortcut: \"" ++ text ++ "\" (" ++ @errorName(err) ++ ")");
        };
    }

    /// Writes the shortcut as `parse` reads it back: the modifiers that are
    /// held, in the order `ctrl`, `alt`, `shift`, `super`, `hyper`, `meta`,
    /// `caps_lock`, `num_lock`, and the key by its character or its tag.
    ///
    /// `space` stands for the space. A character no text shows, such as a
    /// joiner or a combining mark, is written as `U+` and its hex, and so is
    /// an ASCII capital under a modifier, which `parse` would read as the
    /// small letter. A `.char` that is no codepoint is no key and is written
    /// as `U+FFFD`.
    pub fn format(s: Shortcut, w: *Writer) Writer.Error!void {
        const held = s.mods.bits();
        for (modifiers) |m| if (held & m.bit != 0) {
            try w.writeAll(m.name);
            try w.writeByte('+');
        };
        switch (s.key) {
            .char => |cp| try writeChar(w, event.codepoint(cp) orelse 0xfffd, s.mods),
            .f => |n| try w.print("f{d}", .{n}),
            else => try w.writeAll(@tagName(s.key)),
        }
    }
};

/// One modifier by its name: its bit in `Modifiers.bits`.
const Modifier = struct { name: []const u8, bit: u8 };

/// The modifiers in the order `format` writes them.
const modifiers = [_]Modifier{
    .{ .name = "ctrl", .bit = (Modifiers{ .ctrl = true }).bits() },
    .{ .name = "alt", .bit = (Modifiers{ .alt = true }).bits() },
    .{ .name = "shift", .bit = (Modifiers{ .shift = true }).bits() },
    .{ .name = "super", .bit = (Modifiers{ .super = true }).bits() },
    .{ .name = "hyper", .bit = (Modifiers{ .hyper = true }).bits() },
    .{ .name = "meta", .bit = (Modifiers{ .meta = true }).bits() },
    .{ .name = "caps_lock", .bit = (Modifiers{ .caps_lock = true }).bits() },
    .{ .name = "num_lock", .bit = (Modifiers{ .num_lock = true }).bits() },
};

/// The other names modifiers are read by.
const modifier_aliases = [_]Modifier{
    .{ .name = "control", .bit = (Modifiers{ .ctrl = true }).bits() },
    .{ .name = "option", .bit = (Modifiers{ .alt = true }).bits() },
    .{ .name = "opt", .bit = (Modifiers{ .alt = true }).bits() },
    .{ .name = "command", .bit = (Modifiers{ .super = true }).bits() },
    .{ .name = "cmd", .bit = (Modifiers{ .super = true }).bits() },
    .{ .name = "windows", .bit = (Modifiers{ .super = true }).bits() },
    .{ .name = "win", .bit = (Modifiers{ .super = true }).bits() },
};

/// One key by its name.
const Named = struct { name: []const u8, key: Key };

/// Every key that has a name, by its tag, in the order of `Key`.
const named = blk: {
    const info = @typeInfo(Key).@"union";
    var list: [info.field_names.len]Named = undefined;
    var n: usize = 0;
    for (info.field_names, info.field_types) |name, T| {
        if (T != void) continue;
        list[n] = .{ .name = name, .key = @unionInit(Key, name, {}) };
        n += 1;
    }
    break :blk list[0..n].*;
};

/// The other names keys are read by.
const key_aliases = [_]Named{
    .{ .name = "space", .key = .{ .char = ' ' } },
    .{ .name = "plus", .key = .{ .char = '+' } },
    .{ .name = "minus", .key = .{ .char = '-' } },
    .{ .name = "esc", .key = .escape },
    .{ .name = "return", .key = .enter },
    .{ .name = "del", .key = .delete },
    .{ .name = "ins", .key = .insert },
    .{ .name = "pgup", .key = .page_up },
    .{ .name = "pgdn", .key = .page_down },
    .{ .name = "pgdown", .key = .page_down },
};

/// A modifier at the front of a text: its bit, and how many bytes name it.
const Leading = struct { bit: u8, len: usize };

/// The modifier `text` begins with, when a `+` or a `-` follows its name.
/// Without one the word is the key: `caps_lock` alone is that key.
fn leading(text: []const u8) ?Leading {
    for ([_][]const Modifier{ &modifiers, &modifier_aliases }) |list| {
        for (list) |m| {
            const len = texts.matchName(m.name, text) orelse continue;
            if (len < text.len and (text[len] == '+' or text[len] == '-')) return .{ .bit = m.bit, .len = len };
        }
    }
    return null;
}

/// The key a name stands for.
fn keyNamed(text: []const u8) ?Key {
    for ([_][]const Named{ &named, &key_aliases }) |list| {
        for (list) |n| if (texts.isName(n.name, text)) return n.key;
    }
    return null;
}

/// The codepoint `text` is, when it is one and nothing else, and neither a
/// control nor a space.
fn single(text: []const u8) ?u21 {
    const n = std.unicode.utf8ByteSequenceLength(text[0]) catch return null;
    if (n != text.len or strings.hasControl(text)) return null;
    const cp = utf8.decode(text) catch return null;
    return if (cp == ' ') null else cp;
}

/// Four to six hex digits as the codepoint they spell.
fn fromHex(digits: []const u8) Shortcut.ParseError!u21 {
    if (digits.len < 4 or digits.len > 6) return error.MalformedCodepoint;
    var value: u32 = 0;
    for (digits) |c| value = (value << 4) | (std.fmt.charToDigit(c, 16) catch return error.MalformedCodepoint);
    return event.codepoint(value) orelse return error.MalformedCodepoint;
}

/// Whether `cp` under `mods` is an ASCII capital that is read as its small
/// letter: any modifier does it but the two lock states.
fn isFolded(cp: u21, mods: Modifiers) bool {
    var held = mods;
    held.caps_lock = false;
    held.num_lock = false;
    return cp >= 'A' and cp <= 'Z' and held.any();
}

/// Writes the key a character is, in a form that reads back as it.
fn writeChar(w: *Writer, cp: u21, mods: Modifiers) Writer.Error!void {
    if (cp == ' ') return w.writeAll("space");
    if (isFolded(cp, mods) or !shows(cp)) return w.print("U+{X:0>4}", .{cp});
    var buffer: [4]u8 = undefined;
    const n = std.unicode.utf8Encode(cp, &buffer) catch return w.writeAll("U+FFFD");
    try w.writeAll(buffer[0..n]);
}

/// Whether a codepoint alone in a text can be seen there. The ranges are the
/// controls, spaces and default-ignorable codepoints of Unicode a keyboard
/// can send, the combining marks for diacritics, the private use areas and
/// the codepoints that are no character; one that is missing here is still
/// written so that it reads back.
fn shows(cp: u21) bool {
    return switch (cp) {
        0...0x20,
        0x7f...0xa0,
        0xad,
        0x300...0x36f,
        0x61c,
        0x115f...0x1160,
        0x17b4...0x17b5,
        0x180b...0x180f,
        0x2000...0x200f,
        0x2028...0x202f,
        0x205f...0x206f,
        0x20d0...0x20ff,
        0x3000,
        0x3164,
        0xe000...0xf8ff,
        0xfe00...0xfe0f,
        0xfe20...0xfe2f,
        0xfeff,
        0xffa0,
        0xfff0...0xffff,
        0xe0000...0x10ffff,
        => false,
        else => true,
    };
}

const testing = std.testing;

fn shortcutText(s: Shortcut, buffer: []u8) ![]const u8 {
    var w: Writer = .fixed(buffer);
    try w.print("{f}", .{s});
    return w.buffered();
}

fn expectRoundTrip(s: Shortcut) !void {
    var buffer: [Shortcut.max_text_len]u8 = undefined;
    const text = try shortcutText(s, &buffer);
    const back = Shortcut.parse(text) catch |err| {
        std.debug.print("\"{s}\" was written and is refused: {t}\n", .{ text, err });
        return err;
    };
    try testing.expectEqual(s, back);
}

test "every key and every set of modifiers written is read back as the same" {
    // Every set with a key of each kind, and every key with a few sets.
    const kinds = [_]Key{ .{ .char = 'a' }, .{ .char = 'A' }, .{ .char = '+' }, .{ .char = '-' }, .{ .char = ' ' }, .{ .char = 0x301 }, .{ .f = 5 }, .page_up, .num_lock, .left_super };
    for (0..256) |bits| {
        for (kinds) |key| try expectRoundTrip(.{ .key = key, .mods = .fromBits(@intCast(bits)) });
    }
    for ([_]Modifiers{ .{}, .{ .ctrl = true }, .{ .shift = true }, .{ .caps_lock = true }, .fromBits(0xff) }) |mods| {
        for (named) |n| try expectRoundTrip(.{ .key = n.key, .mods = mods });
        for (0..256) |n| try expectRoundTrip(.{ .key = .{ .f = @intCast(n) }, .mods = mods });
        for (0..256) |cp| try expectRoundTrip(.{ .key = .{ .char = @intCast(cp) }, .mods = mods });
    }
}

test "every codepoint written is read back, with a modifier and without" {
    var cp: u32 = 0;
    while (cp <= 0x10ffff) : (cp += if (cp < 0x3000) 1 else 61) {
        const char = event.codepoint(cp) orelse continue;
        try expectRoundTrip(.{ .key = .{ .char = char } });
        try expectRoundTrip(.{ .key = .{ .char = char }, .mods = .{ .super = true } });
    }
}

test "a shortcut is read as people write it, and written one way" {
    const cases = [_]struct { text: []const u8, key: Key, mods: Modifiers = .{}, written: []const u8 }{
        .{ .text = "ctrl+c", .key = .{ .char = 'c' }, .mods = .{ .ctrl = true }, .written = "ctrl+c" },
        .{ .text = "Ctrl+C", .key = .{ .char = 'c' }, .mods = .{ .ctrl = true }, .written = "ctrl+c" },
        .{ .text = "ctrl-c", .key = .{ .char = 'c' }, .mods = .{ .ctrl = true }, .written = "ctrl+c" },
        .{ .text = "Control+c", .key = .{ .char = 'c' }, .mods = .{ .ctrl = true }, .written = "ctrl+c" },
        .{ .text = "shift+tab", .key = .tab, .mods = .{ .shift = true }, .written = "shift+tab" },
        .{ .text = "shift+ctrl+f5", .key = .{ .f = 5 }, .mods = .{ .shift = true, .ctrl = true }, .written = "ctrl+shift+f5" },
        .{ .text = "F12", .key = .{ .f = 12 }, .written = "f12" },
        .{ .text = "f", .key = .{ .char = 'f' }, .written = "f" },
        .{ .text = "G", .key = .{ .char = 'G' }, .written = "G" },
        .{ .text = "shift+G", .key = .{ .char = 'g' }, .mods = .{ .shift = true }, .written = "shift+g" },
        .{ .text = "+", .key = .{ .char = '+' }, .written = "+" },
        .{ .text = "ctrl++", .key = .{ .char = '+' }, .mods = .{ .ctrl = true }, .written = "ctrl++" },
        .{ .text = "ctrl+-", .key = .{ .char = '-' }, .mods = .{ .ctrl = true }, .written = "ctrl+-" },
        .{ .text = "ctrl--", .key = .{ .char = '-' }, .mods = .{ .ctrl = true }, .written = "ctrl+-" },
        .{ .text = "ctrl+plus", .key = .{ .char = '+' }, .mods = .{ .ctrl = true }, .written = "ctrl++" },
        .{ .text = "alt+space", .key = .{ .char = ' ' }, .mods = .{ .alt = true }, .written = "alt+space" },
        .{ .text = "Page Up", .key = .page_up, .written = "page_up" },
        .{ .text = "alt-page-down", .key = .page_down, .mods = .{ .alt = true }, .written = "alt+page_down" },
        .{ .text = "pgdn", .key = .page_down, .written = "page_down" },
        .{ .text = "Esc", .key = .escape, .written = "escape" },
        .{ .text = "cmd+opt+Return", .key = .enter, .mods = .{ .super = true, .alt = true }, .written = "alt+super+enter" },
        .{ .text = "caps_lock", .key = .caps_lock, .written = "caps_lock" },
        .{ .text = "capslock+a", .key = .{ .char = 'a' }, .mods = .{ .caps_lock = true }, .written = "caps_lock+a" },
        .{ .text = "hyper+meta+left_shift", .key = .left_shift, .mods = .{ .hyper = true, .meta = true }, .written = "hyper+meta+left_shift" },
        .{ .text = "KP5", .key = .kp_5, .written = "kp_5" },
        .{ .text = "super+\u{e9}", .key = .{ .char = 0xe9 }, .mods = .{ .super = true }, .written = "super+\u{e9}" },
        .{ .text = "u+200b", .key = .{ .char = 0x200b }, .written = "U+200B" },
        .{ .text = "ctrl+u", .key = .{ .char = 'u' }, .mods = .{ .ctrl = true }, .written = "ctrl+u" },
        .{ .text = "ctrl+U+0043", .key = .{ .char = 'C' }, .mods = .{ .ctrl = true }, .written = "ctrl+U+0043" },
    };
    for (cases) |case| {
        const want: Shortcut = .{ .key = case.key, .mods = case.mods };
        try testing.expectEqual(want, try Shortcut.parse(case.text));
        var buffer: [Shortcut.max_text_len]u8 = undefined;
        try testing.expectEqualStrings(case.written, try shortcutText(want, &buffer));
    }
    try testing.expectEqual(Shortcut{ .key = .{ .char = 'q' }, .mods = .{ .ctrl = true } }, Shortcut.literal("ctrl+q"));
}

test "a refused shortcut is named, with the part of the text at fault" {
    const cases = [_]struct { text: []const u8, err: Shortcut.ParseError, at: []const u8 }{
        .{ .text = "", .err = error.Empty, .at = "" },
        .{ .text = "ctrl+", .err = error.MissingKey, .at = "" },
        .{ .text = "ctrl+shift+", .err = error.MissingKey, .at = "" },
        .{ .text = "ctrl", .err = error.UnknownKey, .at = "ctrl" },
        .{ .text = "ctrl+alt", .err = error.UnknownKey, .at = "alt" },
        .{ .text = "ctrl+nope", .err = error.UnknownKey, .at = "nope" },
        .{ .text = "ctrl+ c", .err = error.UnknownKey, .at = " c" },
        .{ .text = " ", .err = error.UnknownKey, .at = " " },
        .{ .text = "\x01", .err = error.UnknownKey, .at = "\x01" },
        .{ .text = "\xff", .err = error.UnknownKey, .at = "\xff" },
        .{ .text = "e\u{301}", .err = error.UnknownKey, .at = "e\u{301}" },
        .{ .text = "ctl+c", .err = error.UnknownModifier, .at = "ctl" },
        .{ .text = "alt+foo+c", .err = error.UnknownModifier, .at = "foo" },
        .{ .text = "ctrl+shift+control+c", .err = error.RepeatedModifier, .at = "control" },
        .{ .text = "f256", .err = error.OutOfRange, .at = "f256" },
        .{ .text = "alt+U+110000", .err = error.MalformedCodepoint, .at = "U+110000" },
        .{ .text = "U+D800", .err = error.MalformedCodepoint, .at = "U+D800" },
        .{ .text = "U+00zz", .err = error.MalformedCodepoint, .at = "U+00zz" },
        .{ .text = "U+41", .err = error.MalformedCodepoint, .at = "U+41" },
        .{ .text = "ctrl+U+200", .err = error.MalformedCodepoint, .at = "U+200" },
        .{ .text = "u+", .err = error.UnknownKey, .at = "u+" },
        .{ .text = "U+0000041", .err = error.MalformedCodepoint, .at = "U+0000041" },
    };
    for (cases) |case| {
        var place: texts.TextPlace = .{};
        try testing.expectError(case.err, Shortcut.fromText(case.text, &place));
        try testing.expectEqualStrings(case.at, place.of(case.text));
    }
}

test "the longest text is every modifier and the longest name" {
    var longest: usize = 0;
    for (named) |n| {
        var buffer: [Shortcut.max_text_len]u8 = undefined;
        longest = @max(longest, (try shortcutText(.{ .key = n.key, .mods = .fromBits(0xff) }, &buffer)).len);
    }
    try testing.expectEqual(Shortcut.max_text_len, longest);
    try testing.expect(Shortcut.max_text_len <= Shortcut.text_form.max_len);
}

test "a shortcut taken from an event leaves the lock states out and matches it" {
    const ev: event.KeyEvent = .{ .key = .{ .char = 'k' }, .mods = .{ .ctrl = true, .num_lock = true, .caps_lock = true } };
    const s: Shortcut = .of(ev);
    try testing.expectEqual(Shortcut{ .key = .{ .char = 'k' }, .mods = .{ .ctrl = true } }, s);
    try testing.expect(ev.matches(s.key, s.mods));
}

test "a character that is no codepoint is written as one that is" {
    var buffer: [Shortcut.max_text_len]u8 = undefined;
    for ([_]u21{ 0xd800, 0x110000, std.math.maxInt(u21) }) |cp| {
        try testing.expectEqualStrings("U+FFFD", try shortcutText(.{ .key = .{ .char = cp } }, &buffer));
    }
}

test "fuzz reading a shortcut: any text is one that writes and reads back, or a refusal inside it" {
    const fuzz = @import("shakedown");
    const examples = [_][]const u8{ "ctrl+c", "shift+tab", "f5", "ctrl++", "caps_lock+page-up", "U+200B", "cmd+opt+\u{e9}", "ctl+c" };
    const property = struct {
        fn holds(text: []const u8) !void {
            var place: texts.TextPlace = .{};
            const s = Shortcut.fromText(text, &place) catch {
                try testing.expect(place.start <= place.end and place.end <= text.len);
                return;
            };
            try expectRoundTrip(s);
        }

        fn body(_: void, case: *fuzz.Case) !void {
            var input: [48]u8 = undefined;
            try holds(fuzz.gen.mutated(case.source, &input, &examples));
        }
    };
    for (examples) |example| try property.holds(example);
    try fuzz.check(testing.allocator, {}, property.body, .{});
}
