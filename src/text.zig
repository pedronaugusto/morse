//! Text a person writes for a value of this package: a colour in a theme, a
//! key in a table of bindings. What the two readings share is here: where a
//! refused text went wrong, and how freely a name may be spelled.
//!
//! The readings themselves are beside the values, as `Color.parse` and
//! `Shortcut.parse`. Nothing here reads what a terminal sends.

const std = @import("std");

/// The part of a text its reading refused: the bytes from `start` up to
/// `end`. The error says what is wrong with them.
///
/// Both ends are the text's length when something is missing from its end,
/// and both are zero for a text that is empty.
pub const TextPlace = struct {
    /// Where the refused part begins, in bytes from the start of the text.
    start: usize = 0,
    /// The first byte after it.
    end: usize = 0,

    /// The refused part of `text`, the text that was read. Empty when `text`
    /// is shorter than the one the place was found in.
    pub fn of(place: TextPlace, text: []const u8) []const u8 {
        const end = @min(place.end, text.len);
        return text[@min(place.start, end)..end];
    }
};

/// Keeps the part from `start` to `end` in `place`, when a caller asked.
pub fn note(place: ?*TextPlace, start: usize, end: usize) void {
    if (place) |p| p.* = .{ .start = start, .end = end };
}

/// How many bytes at the front of `text` spell `name`, or null when they do
/// not.
///
/// `name` is in lower case with `_` between its words. In `text` a letter
/// may be in either case, and an `_` may be an `_`, a `-`, a space or
/// nothing at all: `page_up`, `Page-Up` and `pageup` are one name.
pub fn matchName(name: []const u8, text: []const u8) ?usize {
    var i: usize = 0;
    for (name) |c| {
        if (c == '_') {
            if (i < text.len and isJoin(text[i])) i += 1;
            continue;
        }
        if (i == text.len or std.ascii.toLower(text[i]) != c) return null;
        i += 1;
    }
    return i;
}

/// Whether all of `text` spells `name`, as `matchName` reads it.
pub fn isName(name: []const u8, text: []const u8) bool {
    return matchName(name, text) == text.len;
}

/// A byte that may stand between the words of a name.
pub fn isJoin(b: u8) bool {
    return b == '_' or b == '-' or b == ' ';
}

/// Whether `text` holds a digit at least and nothing but digits.
pub fn isDigits(text: []const u8) bool {
    for (text) |b| if (!std.ascii.isDigit(b)) return false;
    return text.len != 0;
}

test "a name is read in either case, with its words joined or apart" {
    for ([_][]const u8{ "page_up", "pageup", "PageUp", "Page-Up", "PAGE UP" }) |text| {
        try std.testing.expect(isName("page_up", text));
    }
    for ([_][]const u8{ "", "page", "page__up", "p_ageup", "page_up ", "page_ups" }) |text| {
        try std.testing.expect(!isName("page_up", text));
    }
    try std.testing.expectEqual(@as(?usize, 4), matchName("ctrl", "ctrl+c"));
    try std.testing.expectEqual(@as(?usize, null), matchName("ctrl", "ctr"));
}

test "a place gives its part of the text and never reaches outside it" {
    const place: TextPlace = .{ .start = 5, .end = 9 };
    try std.testing.expectEqualStrings("nope", place.of("ctrl+nope"));
    try std.testing.expectEqualStrings("n", place.of("ctrl+n"));
    try std.testing.expectEqualStrings("", place.of("a"));
}
