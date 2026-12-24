//! Keyboard input: the bytes a terminal sends when a key goes down, turned
//! back into the key.
//!
//! This is where the byte stream's partial sequences are held between calls,
//! in a buffer the caller owns. It has to: a key arrives as up to about a
//! hundred bytes and a read can end anywhere, so something has to remember
//! half a sequence until the rest of it arrives. `KeyParser` is that
//! something. `console.Decoder` separately holds the state of console records
//! that arrive through the Windows record interface rather than this stream.
//!
//! Five keyboard protocols reach a program through the same byte stream and
//! `KeyParser` reads all of them:
//!
//! - the kitty keyboard protocol, at every flag level — `CSI u` with the
//!   codepoint, the alternate keys, the event type and the associated text;
//! - the legacy xterm and VT sequences — `CSI` and `SS3` arrows, the
//!   `CSI n ~` function keys, and modifiers as a `;2` to `;8` parameter;
//! - xterm's `modifyOtherKeys`, which spells a modified key as
//!   `CSI 27 ; modifiers ; codepoint ~`;
//! - win32 input mode, which sends a console's key records as
//!   `CSI Vk ; Sc ; Uc ; Kd ; Cs ; Rc _`;
//! - and plain text, which is just UTF-8 with the C0 controls standing for
//!   the keys they have always stood for.
//!
//! Bracketed paste and focus reporting arrive on the same stream, so they are
//! events here too rather than a second parser over the same bytes.
//!
//! The parser reads what it frames. A mouse report comes out as `Event.mouse`,
//! and a recognized query answer as `Event.reply`, holding a typed `Reply`.
//! Callers match those variants directly; the parsers such as `parseMouse`
//! and `parseModeReply` are for sequences the caller framed itself.
//! An unknown sequence comes out whole as `Event.unhandled`. Framing and
//! decoding the stream once, in one place, is the point.
//!
//! What this file will never hold: a key map. Which key means quit, which
//! chord opens a pane, and how long to wait before settling a lone `ESC` are
//! all decisions above this layer. It says which key was pressed and with
//! what held, and stops there.

const std = @import("std");
const aegis = @import("aegis");
const utf8 = @import("utf8.zig");
const corpus = @import("shakedown").corpus;
const framing = @import("framing.zig");
const mouse = @import("mouse.zig");
const query = @import("query.zig");
const replies = @import("reply.zig");
const seq = @import("seq.zig");
const strings = @import("strings.zig");
const win32 = @import("win32.zig");
const key_types = @import("key/event.zig");
const key_encode = @import("key/encode.zig");
const codepoint = key_types.codepoint;
const protocolKey = key_types.protocolKey;

/// Which way round the terminal's palette is, as mode 2031 reports it.
/// Aliased from `query`, where the question that asks for it lives.
const ColorScheme = query.ColorScheme;

//=========================================================================
// What a key is.
//=========================================================================

/// A key, either the codepoint it stands for or the name it goes by.
///
/// `char` carries the key itself, not the character it produced: the terminal
/// reports the unshifted, current-layout codepoint, so `shift` and `a` is
/// `.{ .char = 'a' }` with `Modifiers.shift` set, and the `A` that reached the
/// screen is in `KeyEvent.shifted` or `KeyEvent.text` when the terminal said.
pub const Key = @import("key/event.zig").Key;

/// Which modifiers were held, in the bit order the kitty keyboard protocol
/// numbers them: `shift` is bit 1.
///
/// A terminal spells these as the bitmask plus one, so a parameter of `5` is
/// bits `4`, which is `ctrl`. That offset lives in the parser, not here.
pub const Modifiers = @import("key/event.zig").Modifiers;

/// What happened to the key.
///
/// Kitty reports repeats and releases when `KittyFlags.report_event_types`
/// is enabled. Win32 input mode also carries repeats and releases;
/// `KeyParser.report_key_up` decides whether its releases are returned.
/// Plain text and the legacy keyboard sequences report presses.
pub const Kind = @import("key/event.zig").Kind;

/// One keypress.
///
/// A value, not a view: nothing here borrows, so an event can be stored,
/// compared and passed on long after the bytes it came from are gone.
pub const KeyEvent = @import("key/event.zig").KeyEvent;

/// How big the terminal became, as an in-band resize report gives it.
///
/// The pixel fields are the size of the text area, not of the window: a
/// terminal with a border reports the inside of it. Both are zero on a
/// terminal that does not know its own pixel size, which is every terminal
/// that is not drawing the glyphs itself -- a multiplexer, most obviously --
/// so a program that divides by them must check first.
pub const Resize = @import("key/event.zig").Resize;

/// One thing that arrived on the terminal's input.
pub const Event = union(enum) {
    /// A key went down, repeated, or came up.
    key: KeyEvent,
    /// A bracketed paste began (`CSI 200 ~`). What follows until `paste_end`
    /// was pasted rather than typed.
    paste_start,
    /// A bracketed paste ended (`CSI 201 ~`).
    paste_end,
    /// The window took focus (`CSI I`).
    focus_in,
    /// The window lost focus (`CSI O`).
    focus_out,
    /// The terminal resized, and said so on the input stream rather than
    /// through a signal (`CSI 48 ; ... t`, DEC mode 2048).
    ///
    /// Only a terminal asked for `inBandResize` sends these. It is the one
    /// way a program learns its own size without asking the operating
    /// system, which is what makes it work unchanged down a pipe, inside a
    /// multiplexer, and on a machine whose terminal is somewhere else.
    ///
    /// The first one arrives on being asked, before anything has resized,
    /// so a program that turns the mode on has already asked its size.
    resize: Resize,
    /// The terminal's palette became light or dark, and it said so on the
    /// input stream (`CSI ? 997 ; 1 n` or `; 2 n`).
    ///
    /// A terminal asked for `colorScheme`, mode 2031, sends these unprompted
    /// whenever the palette changes; the same sequence is the answer to
    /// `queryColorScheme`, so a program that asked once and then asked to be
    /// told sees both here and needs to tell neither apart.
    color_scheme: ColorScheme,
    /// The mouse moved, or a button went down or came up: an SGR report
    /// (mode 1006, or 1016 in pixels when `KeyParser.mouse_pixels` says
    /// so), an rxvt one (1015) or a legacy X10 one.
    mouse: mouse.MouseEvent,
    /// The terminal's answer to a question: a mode's state, its colours, a
    /// size, a graphics acknowledgement, its identity, a capability. See
    /// `Reply`. Where it carries bytes it borrows them from the parser's
    /// buffer, on the same terms as `unhandled`; the rest is a value.
    reply: replies.Reply,
    /// A complete sequence the parser framed and cannot read: nothing this
    /// package asks for is answered this way, and neither is any key. Or the
    /// part of a sequence that arrived before a byte that cannot stand in
    /// it, which abandons it: that byte is read next, as what it begins.
    ///
    /// Borrowed from the parser's buffer, and valid only until the next call
    /// to `Events.next`, `KeyParser.feed` or `KeyParser.flush`. Copy it if it
    /// has to outlive that.
    unhandled: []const u8,
    /// A run of printable text: what was pasted, or what a fast typist or an
    /// input method produced between one sequence and the next.
    ///
    /// Valid UTF-8 with no control in it, C1 included, never empty, and
    /// never one codepoint — a single printable codepoint is a keypress and
    /// arrives as `key`, because that is what it is. Two or more in a row are
    /// text, and handing back the slice is the difference between a megabyte
    /// of pasted text costing one event and costing a million: a `KeyEvent`
    /// is forty-odd bytes built per character, against a slice that copies
    /// nothing.
    ///
    /// A run is cut wherever the bytes run out, so the same paste may arrive
    /// as several runs and a program that cares about the whole of it must
    /// join them. It carries no modifiers: text that arrived with a modifier
    /// held is a keypress, not text.
    ///
    /// Borrowed from the parser's buffer on the same terms as `unhandled`.
    text: []const u8,
    /// A sequence longer than the caller's buffer arrived, and this many
    /// bytes of it were dropped.
    ///
    /// The parser holds one sequence at a time, so a sequence that does not
    /// fit cannot be handed back whole. What it can do is say so, and pick
    /// the stream up at the end of that sequence rather than in the middle
    /// of it — the bytes inside an OSC 52 reply are base64, and read as
    /// input they are keypresses the user did not type.
    ///
    /// It is reported once, when the end of the sequence has gone by, and
    /// the count is every byte of it. A stream that stops before that end
    /// reports on `KeyParser.flush` instead.
    ///
    /// The cure is a bigger buffer: `KeyParser.min_buffer` covers keys, and
    /// a program that asks the terminal questions has to cover the answers.
    overflow: usize,

    /// Bytes needed to keep this event after the parser advances. A key
    /// and every other arm holding only values need no storage.
    pub fn copySize(ev: Event) framing.ByteCount {
        return switch (ev) {
            .reply => |r| r.copySize(),
            .text, .unhandled => |bytes| framing.ByteCount.fromRaw(bytes.len),
            else => framing.ByteCount.fromRaw(0),
        };
    }

    /// `copy`'s `out` is shorter than `copySize` says the event needs.
    pub const CopyError = error{NoSpaceLeft};

    /// Copies borrowed text, sequences and reply fields into caller-owned
    /// `out`. The returned event is valid until `out` changes or is freed,
    /// even after the parser advances. No allocation; use `copySize` to
    /// allocate exactly when needed. `NoSpaceLeft` leaves `out` unchanged.
    pub fn copy(ev: Event, out: []u8) CopyError!Event {
        switch (ev) {
            .reply => |r| return .{ .reply = try r.copy(out) },
            .text, .unhandled => |bytes| {
                if (out.len < bytes.len) return error.NoSpaceLeft;
                @memmove(out[0..bytes.len], bytes);
                return if (ev == .text) .{ .text = out[0..bytes.len] } else .{ .unhandled = out[0..bytes.len] };
            },
            else => return ev,
        }
    }
};

//=========================================================================
// The parser.
//=========================================================================

/// A byte stream turned into events, over a buffer the caller owns.
///
/// The buffer holds only what has arrived and not yet been read as a
/// sequence, so `min_buffer` bytes is enough for keys alone. A program that
/// also asks the terminal for the clipboard wants kilobytes, because an
/// OSC 52 reply is as long as what was copied and it arrives on this same
/// stream: a sequence longer than the buffer is the one thing this parser
/// drops.
///
/// The parser reads the input; it does not read the terminal. When a key
/// event arrives is the caller's problem, and so is the timeout the lone
/// `ESC` needs — see `flush`.
pub const KeyParser = struct {
    /// The smallest buffer this parser accepts: as long as the longest
    /// sequence a terminal sends for a key whose text a `KeyEvent` holds
    /// whole. That is a kitty key with both its alternates, every modifier,
    /// its event type, `KeyEvent.text_capacity` bytes of text and its serial,
    /// each number as wide as the protocol lets it be.
    ///
    /// The protocol does not bound the text a key may carry. A key with more
    /// than an event holds is read with its text cut there when its sequence
    /// fits the buffer, and is an `Event.overflow` when it does not.
    ///
    /// The same parser frames the replies that arrive on the same stream,
    /// and an OSC, DCS or APC reply is as long as whatever it carries: a
    /// clipboard reply is as long as what was copied, a capability reply as
    /// long as the capability. A sequence longer than the buffer cannot be
    /// handed back, and is refused by name — `Event.overflow`, saying how
    /// many bytes went — rather than being let through as the keypresses
    /// its bytes look like. Size the buffer for the questions the program
    /// asks.
    pub const min_buffer = seq.csi.len +
        // The key, its shifted form and its base layout form: codepoints.
        "1114111:1114111:1114111".len +
        // The bitmask of all eight modifiers and one, and the event type.
        ";256:3".len +
        // The text takes most in the ASCII letters whose number has three
        // digits: four bytes with a separator for one byte of text, where a
        // codepoint of n bytes takes at most 5, 6 and 8 for n of 2, 3 and 4.
        KeyEvent.text_capacity * ";126".len +
        // The serial of the event, which this parser reads past.
        ";2147483647".len +
        "u".len;

    /// What a sequence too long for the buffer is still waiting for, while
    /// the rest of it is skipped past. Kept only by `KeyParser`: the type of
    /// a private field.
    pub const Skipping = enum {
        /// A control string: `OSC`, `DCS`, `SOS`, `PM` or `APC`. It ends at
        /// `BEL`, at the `ESC` that either opens its `ST` or begins the next
        /// sequence, or in front of the `CAN` or `SUB` that cancels it.
        string,
        /// A `CSI`: it ends at its final byte, `@` to `~`. Like the two
        /// below, it is abandoned in front of a byte that can neither stand
        /// in it nor end it.
        csi,
        /// An `SS3`, which has digits and what lies up to `?` in front of the
        /// same final bytes.
        ss3,
        /// A short escape, which has the bytes from space to `/` in front of
        /// a final byte `0` to `~`.
        escape,
    };

    // A caller sets `report_key_up` and `mouse_pixels`, and nothing else:
    // every field documented `Private:` is the parser's own state, and
    // writing one breaks what the parser relies on.

    /// Private: the caller's buffer, given to `init`. Bytes between `start` and
    /// `end` are what has arrived and not yet been read.
    buffer: []u8,
    /// Private: where the unread bytes begin.
    start: usize = 0,
    /// Private: where the unread bytes end.
    end: usize = 0,
    /// Report the key coming up as well as going down, in win32 input mode.
    /// One of the two fields a caller sets.
    ///
    /// Mode 9001 reports both halves of every keystroke, which is twice what
    /// a program that only wants what was typed asks for, so the up half is
    /// dropped unless this is set. It changes nothing about the other
    /// protocols: a kitty release arrives only when the terminal was asked
    /// for event types, and is always reported.
    ///
    /// A character composed with Alt and the keypad comes as a press either
    /// way, and stands for the release of the Alt key; the digits it was
    /// typed with are reported neither down nor up.
    report_key_up: bool = false,
    /// Whether SGR mouse reports are in pixels, which is mode 1016 and not
    /// something the report itself says: the encoding is the same as 1006.
    /// A program that asked for `Mouse.Encoding.sgr_pixels` sets this, and
    /// the parser marks each `MouseEvent` it reads as `pixels`. The other
    /// field a caller sets.
    mouse_pixels: bool = false,
    /// Private: a key still owed repeats, and how many. One win32 sequence can stand
    /// for several keypresses.
    repeating: ?KeyEvent = null,
    /// Private: how many more times `repeating` is still to be reported.
    repeat_left: u16 = 0,
    /// Private: where a console character that takes more than one sequence is held
    /// while the rest of it arrives: the halves of a surrogate pair, and the
    /// keypad digits of an Alt composition. Win32 input mode only; every
    /// other protocol spells a character in one sequence.
    console: win32.State = .{},
    /// Private: the tail of a sequence too long for the buffer, still being skipped.
    skipping: ?Skipping = null,
    /// Private: how many bytes of that sequence have been dropped so far.
    dropped: usize = 0,
    /// Private: the last decode needs more bytes, rather than another decode
    /// of the same prefix.
    waiting: bool = false,
    /// Private: how many of the unread bytes the last decode has read
    /// without reaching the end of the sequence they begin, less the last of
    /// them, which may be an `ESC` the next byte decides. The next decode
    /// goes on from there, so a long sequence that arrives a few bytes at a
    /// time is read once.
    seen: usize = 0,
    /// Private: a paste has begun and not ended, and what arrives is its text.
    pasting: bool = false,

    /// A parser over `buffer`, which must be at least `min_buffer` bytes.
    pub fn init(buffer: []u8) KeyParser {
        aegis.assert.invariant(buffer.len >= min_buffer, "buffer.len >= min_buffer");
        return .{ .buffer = buffer };
    }

    fn assertValid(p: *const KeyParser) void {
        aegis.assert.invariant(p.buffer.len >= min_buffer, "p.buffer.len >= min_buffer");
        aegis.assert.invariant(p.start <= p.end, "p.start <= p.end");
        aegis.assert.invariant(p.end <= p.buffer.len, "p.end <= p.buffer.len");
        aegis.assert.invariant(p.seen <= p.end - p.start, "p.seen <= p.end - p.start");
    }

    /// Hands `bytes` to the parser and returns the events they complete.
    ///
    /// Run the returned iterator to null before the next call, or keep its
    /// `Events.remainder` and pass that slice to the next `feed`. The iterator
    /// is what moves bytes out of `bytes` and into the parser; the natural
    /// read loop drains it:
    ///
    /// ```zig
    /// var events = parser.feed(buf[0..n]);
    /// while (events.next()) |event| { ... }
    /// ```
    pub fn feed(p: *KeyParser, bytes: []const u8) Events {
        p.assertValid();
        return .{ .parser = p, .fresh = bytes };
    }

    /// The bytes held back because they are the start of a sequence and the
    /// rest of it has not arrived.
    ///
    /// Empty whenever the last iterator was run to null and the input ended
    /// on a sequence boundary. A caller timing the lone `ESC` asks
    /// `undecided`, which reads this: a single `0x1b` here, unchanged since
    /// the last read, is a user who pressed Escape.
    ///
    /// Borrowed from the parser's buffer, on the same terms as
    /// `Event.unhandled`.
    pub fn pending(p: *const KeyParser) []const u8 {
        p.assertValid();
        return p.buffer[p.start..p.end];
    }

    /// Decides what a pending sequence was, on the caller's timeout, and
    /// empties the buffer either way.
    ///
    /// A lone `ESC` is the ambiguity every terminal program has: the byte is
    /// both the Escape key and the first byte of every sequence, and nothing
    /// in the stream says which. This parser never guesses — it holds the
    /// byte and reports nothing — so a program that wants Escape must call
    /// this when the input has been quiet for long enough. How long is
    /// policy, not protocol; a few tens of milliseconds is what terminal
    /// programs use, and a terminal asked for
    /// `KittyFlags.disambiguate_escape_codes` removes the need entirely by
    /// spelling Escape as `CSI 27 u`.
    ///
    /// Returns the Escape key for a pending lone `ESC`, and `alt` with the
    /// second byte for a pending two-byte introducer: `ESC` and one of `[`,
    /// `O`, `]`, `P`, `X`, `^`, `_`, a space or `!` to `/`, which are the
    /// other byte strings that are both a key and the start of a sequence.
    /// Anything longer is a sequence the terminal began and did not finish:
    /// it is discarded and this returns null.
    pub fn flush(p: *KeyParser) ?Event {
        const held = p.pending();
        defer {
            p.start = 0;
            p.end = 0;
            p.waiting = false;
            p.seen = 0;
        }
        // A sequence too long for the buffer whose end never arrived. The
        // bytes are already gone; what is owed is the count.
        if (p.skipping != null) {
            p.skipping = null;
            const dropped = p.dropped + held.len;
            p.dropped = 0;
            return .{ .overflow = dropped };
        }
        if (!p.undecided()) return null;
        if (held.len == 1) return .{ .key = .{ .key = .escape } };
        return .{ .key = .{ .key = .{ .char = held[1] }, .mods = .{ .alt = true } } };
    }

    /// Whether what is pending is a key as well as the start of a sequence,
    /// which only time can settle: a lone `ESC`, or an `ESC` and the one
    /// byte that introduces a sequence, such as `ESC [` or `ESC ]`.
    ///
    /// Exactly the bytes `flush` turns into a key. A program that waits on
    /// its input with a timeout uses this to decide whether the escape
    /// timeout applies: while it is true, a quiet input means the user
    /// pressed the key, and the program calls `flush`; while it is false,
    /// either nothing is pending or what is pending is a sequence whose end
    /// is still to arrive, and only more input settles it. False while the
    /// tail of an over-long sequence is being skipped, which `flush` reports
    /// as an overflow rather than as a key.
    pub fn undecided(p: *const KeyParser) bool {
        if (p.skipping != null) return false;
        const held = p.pending();
        return switch (held.len) {
            1 => held[0] == seq.esc,
            2 => held[0] == seq.esc and introduces(held[1]),
            else => false,
        };
    }

    /// A framed sequence read as the mouse report or the reply it is, when
    /// it is one; anything else as it came.
    fn read(p: *const KeyParser, event: Event) Event {
        const bytes = switch (event) {
            .unhandled => |b| b,
            else => return event,
        };
        if (mouse.parseMouse(bytes)) |m| {
            var ev = m;
            ev.pixels = p.mouse_pixels;
            return .{ .mouse = ev };
        }
        if (mouse.parseMouseX10(bytes)) |m| return .{ .mouse = m };
        if (mouse.parseMouseRxvt(bytes)) |m| return .{ .mouse = m };
        if (replies.Reply.parse(bytes)) |r| return .{ .reply = r };
        return event;
    }

    /// Throws away whatever is pending. What a program calls after it has
    /// been suspended, or after the terminal has been reset underneath it,
    /// because the bytes from before are no longer part of anything.
    pub fn reset(p: *KeyParser) void {
        p.assertValid();
        defer p.assertValid();
        p.start = 0;
        p.end = 0;
        p.repeating = null;
        p.repeat_left = 0;
        p.console.reset();
        p.skipping = null;
        p.dropped = 0;
        p.waiting = false;
        p.seen = 0;
        p.pasting = false;
    }

    /// Moves the unread bytes to the front, making room at the end.
    fn compact(p: *KeyParser) void {
        p.assertValid();
        defer p.assertValid();
        if (p.start == 0) return;
        @memmove(p.buffer[0 .. p.end - p.start], p.buffer[p.start..p.end]);
        p.end -= p.start;
        p.start = 0;
    }
};

/// The events one `feed` completes, in the order they arrived.
pub const Events = struct {
    /// The parser these events come out of, and whose buffer they borrow.
    parser: *KeyParser,
    /// What is left of the bytes handed to `feed`.
    fresh: []const u8,

    /// The part of the slice passed to `feed` that has not entered the parser.
    ///
    /// This makes stopping an iterator early recoverable. Bytes already
    /// copied into the parser remain there; pass this slice to the next
    /// `feed` before any newer input and iteration resumes in stream order.
    /// The slice borrows from the original input and has the same lifetime.
    pub fn remainder(it: *const Events) []const u8 {
        return it.fresh;
    }

    /// The next event, or null when what is left is a partial sequence — or
    /// nothing.
    ///
    /// Null does not mean the parser is empty: see `KeyParser.pending`.
    pub fn next(it: *Events) ?Event {
        it.parser.assertValid();
        defer it.parser.assertValid();
        const p = it.parser;
        if (p.repeating == null and p.skipping == null and p.start == p.end) {
            if (it.fresh.len == 0) return null;
            if (it.fresh.len == 1 and it.fresh[0] < 0x80 and it.fresh[0] != seq.esc) {
                // A single ASCII key owns its text. Nothing needs to survive
                // this call in the retained buffer, including control keys.
                const byte = it.fresh[0];
                const event: Event = if (byte >= 0x20 and byte < 0x7f) .{ .key = asciiText(byte) } else decodePlain(it.fresh, .{}, 0).ready.event;
                it.fresh = it.fresh[1..];
                return event;
            }
        }
        if (p.waiting and it.fresh.len == 1 and p.end - p.start == 2 and
            p.buffer[p.start] == seq.esc and p.buffer[p.start + 1] == '[')
        {
            if (bareCsiEvent(it.fresh[0])) |event| {
                // This final completes a key or focus event, both values.
                // The two-byte introducer no longer needs to be retained.
                p.start = 0;
                p.end = 0;
                p.waiting = false;
                p.seen = 0;
                it.fresh = it.fresh[1..];
                return event;
            }
        }
        // Everything below stays in this function. Split into a function of
        // its own, the event it returns lands in a temporary and is copied
        // again on the way out, once for every buffered event.

        // A repeat owed from a win32 sequence comes before any new bytes, so
        // that a held key arrives in the order it was typed.
        if (p.repeating) |held| {
            p.repeat_left -= 1;
            if (p.repeat_left == 0) p.repeating = null;
            var again = held;
            again.kind = .repeat;
            return .{ .key = again };
        }

        while (true) {
            // The tail of a sequence that did not fit comes before anything
            // else: the stream is picked up at its end, not in its middle.
            if (p.skipping != null) return it.skipOverflow();

            // Topping up here rather than in `feed` is what lets one feed of
            // many kilobytes drain through a buffer of a few dozen bytes.
            // Only when the buffer has run dry, though: a top-up moves the
            // unread bytes to the front, so one per event costs the whole
            // buffer per keypress and costs more the larger the buffer is.
            // The other place it is done is on `.incomplete`, which is the
            // only other time more bytes can change the answer.
            if (p.waiting) {
                if (it.fresh.len == 0) return null;
                _ = it.fill();
                p.waiting = false;
            } else if (p.start == p.end and it.fresh.len != 0) {
                _ = it.fill();
            }

            if (p.start == p.end) return null;

            switch (decode(p.buffer[p.start..p.end], p.seen, p.pasting, p.report_key_up, &p.console)) {
                .ready => |done| {
                    p.start += done.len;
                    p.seen = 0;
                    if (done.repeat > 1) switch (done.event) {
                        .key => |ev| {
                            p.repeating = ev;
                            p.repeat_left = done.repeat - 1;
                        },
                        else => {},
                    };
                    switch (done.event) {
                        .paste_start => p.pasting = true,
                        .paste_end => p.pasting = false,
                        else => {},
                    }
                    return p.read(done.event);
                },
                .skip => |n| {
                    p.start += n;
                    p.seen = 0;
                    continue;
                },
                .incomplete => {
                    p.seen = p.end - p.start - 1;
                    // The start of a sequence and not the whole of it. More
                    // of this feed may finish it; nothing else can.
                    if (it.fresh.len != 0 and it.fill() != 0) continue;

                    // A full buffer that is still the start of something is
                    // a sequence longer than the caller sized for. Nothing
                    // more can arrive to complete it, so what is here goes
                    // and the rest of it is skipped to its end -- which is
                    // the only place this parser drops bytes, and the one
                    // thing it reports rather than decodes.
                    if (p.end - p.start == p.buffer.len) {
                        p.skipping = overflowKind(p.buffer[p.start..p.end]);
                        // A final ESC in a string is undecided: it may be
                        // half of ST, or the start of the next sequence.
                        // Keep it in the same buffer until its next byte
                        // arrives, as skipOverflow does at later boundaries.
                        const kept: usize = @intFromBool(p.skipping == .string and
                            p.buffer[p.end - 1] == seq.esc);
                        p.dropped = p.buffer.len - kept;
                        if (kept != 0) p.buffer[0] = seq.esc;
                        p.start = 0;
                        p.end = kept;
                        p.seen = 0;
                        continue;
                    }
                    p.waiting = true;
                    return null;
                },
            }
        }
    }

    /// Skips what is left of a sequence too long for the buffer, and reports
    /// it once its end has gone by.
    ///
    /// Null means the feed ran out first: the parser stays in this state and
    /// the next feed goes on skipping, so the sequence is left behind at its
    /// own end however many reads it spans.
    fn skipOverflow(it: *Events) ?Event {
        const p = it.parser;
        const kind = p.skipping.?;
        outer: while (true) {
            while (p.start < p.end) {
                const b = p.buffer[p.start];
                switch (kind) {
                    .string => {
                        // Left where it is, as the key it is.
                        if (b == seq.can or b == seq.sub) break :outer;
                        if (b == seq.bel) {
                            p.start += 1;
                            p.dropped += 1;
                            break :outer;
                        }
                        if (b == seq.esc) {
                            // `ST` ends the string; a bare `ESC` is the next
                            // sequence and is left where it is.
                            if (p.end - p.start < 2) break;
                            if (p.buffer[p.start + 1] == '\\') {
                                p.start += 2;
                                p.dropped += 2;
                            }
                            break :outer;
                        }
                    },
                    .csi, .ss3, .escape => {
                        // The first byte that may stand in one, and the
                        // first that may end it.
                        const first: u8 = if (kind == .ss3) 0x30 else 0x20;
                        const final: u8 = if (kind == .escape) 0x30 else 0x40;
                        // Left where it is, as what it begins.
                        if (b < first or b > 0x7e) break :outer;
                        if (b >= final) {
                            p.start += 1;
                            p.dropped += 1;
                            break :outer;
                        }
                    },
                }
                p.start += 1;
                p.dropped += 1;
            }
            if (it.fresh.len == 0) return null;
            _ = it.fill();
        }

        p.skipping = null;
        const dropped = p.dropped;
        p.dropped = 0;
        return .{ .overflow = dropped };
    }

    /// Moves as much of the unread input into the parser's buffer as will
    /// fit, and says how many bytes that was.
    ///
    /// Zero means the buffer is full of a sequence that is not finished,
    /// which is the one case the parser cannot resolve by waiting.
    fn fill(it: *Events) usize {
        const p = it.parser;
        p.compact();
        const take = @min(p.buffer.len - p.end, it.fresh.len);
        if (take == 1) {
            p.buffer[p.end] = it.fresh[0];
        } else {
            @memcpy(p.buffer[p.end..][0..take], it.fresh[0..take]);
        }
        p.end += take;
        it.fresh = it.fresh[take..];
        return take;
    }
};

//=========================================================================
// Decoding one sequence off the front of a byte string.
//=========================================================================

/// What an over-long sequence is, which says where the rest of it ends.
///
/// Read off the two bytes that introduced it, which are still at the front of
/// the buffer when the overflow is noticed. Nothing else fills one: a
/// codepoint and `ESC` with a key are shorter than any buffer.
fn overflowKind(bytes: []const u8) KeyParser.Skipping {
    aegis.assert.invariant(bytes.len >= 2, "bytes.len >= 2");
    aegis.assert.invariant(bytes[0] == seq.esc, "bytes[0] == seq.esc");
    return switch (bytes[1]) {
        ']', 'P', 'X', '^', '_' => .string,
        '[' => .csi,
        'O' => .ss3,
        else => .escape,
    };
}

/// What the decoder made of the bytes in front of it.
const Decoded = union(enum) {
    /// An event, how many bytes it used, and how many times it happened.
    ///
    /// `repeat` is one for every sequence but win32 input mode's, which
    /// carries a count because a console reports auto-repeat as one record
    /// rather than as many.
    ready: struct { event: Event, len: usize, repeat: u16 = 1 },
    /// The start of something; more bytes may complete it.
    incomplete,
    /// Not the start of anything. Drop this many bytes and look again.
    skip: usize,
};

fn ready(event: Event, len: usize) Decoded {
    return .{ .ready = .{ .event = event, .len = len } };
}

/// Reads one event off the front of `bytes`, which is never empty.
///
/// `seen` is zero, or how many of `bytes` an earlier call that returned
/// `.incomplete` had, less one at least: those are not searched again for
/// the end of the sequence. `pasting` says the bytes are a paste's.
fn decode(bytes: []const u8, seen: usize, pasting: bool, report_key_up: bool, console: *win32.State) Decoded {
    aegis.assert.invariant(bytes.len != 0, "bytes.len != 0");
    aegis.assert.invariant(seen <= bytes.len, "seen <= bytes.len");
    if (bytes[0] == seq.esc) return decodeEscape(bytes, seen, pasting, report_key_up, console);
    return decodeRun(bytes);
}

/// Where the run of bytes in `first` to `last` that starts at `start` ends.
///
/// When the byte at `start` and the last of the `seen` bytes both belong to
/// the run, so does everything between them, and none of it is read again: a
/// sequence holds each of its runs once. The one that does not is a `CSI`
/// with a parameter byte behind an intermediate. There the run takes in what
/// lies between, which moves no end, and leaves nothing `scanParams` or a
/// final byte reads as a key.
fn runEnd(bytes: []const u8, start: usize, seen: usize, first: u8, last: u8) usize {
    var i = start;
    if (start < seen and bytes[start] >= first and bytes[start] <= last and
        bytes[seen - 1] >= first and bytes[seen - 1] <= last) i = seen;
    while (i < bytes.len and bytes[i] >= first and bytes[i] <= last) : (i += 1) {}
    return i;
}

/// Reads a run of printable text off the front of `bytes`, or one key when
/// what is there is a single codepoint, a control code, or neither.
///
/// The run stops at the first byte that is not printable text -- a control
/// code, `DEL` and the C1 range among them, or a byte that is not valid
/// UTF-8 -- and at a codepoint the bytes do not hold the whole of, which is
/// left for the read that completes it.
fn decodeRun(bytes: []const u8) Decoded {
    var len: usize = 0;
    var codepoints: usize = 0;
    while (len < bytes.len) {
        const b = bytes[len];
        if (b < 0x20 or b == 0x7f) break;
        if (b < 0x80) {
            len += 1;
            codepoints += 1;
            continue;
        }
        switch (utf8.codepoint(bytes[len..])) {
            .text => |n| len += n,
            .control, .invalid, .partial => break,
        }
        codepoints += 1;
    }
    // One codepoint is a keypress, and so is anything that is not text at
    // all: `decodePlain` reads the control codes and reports the bytes a
    // key produced, which a run does not do.
    if (codepoints < 2) return decodePlain(bytes, .{}, 0);
    return ready(.{ .text = bytes[0..len] }, len);
}

// An unmodified printable ASCII key, including its owned text.
fn asciiText(byte: u8) KeyEvent {
    var event: KeyEvent = .{ .key = .{ .char = byte }, .text_len = 1 };
    event.text_buffer[0] = byte;
    return event;
}

/// Reads a key that is not introduced by `ESC`: a C0 control, or UTF-8 text.
///
/// `prefix` is how many bytes came before `bytes` in the sequence being
/// decoded, so that the `ESC`-prefixed alt form can reuse this and still
/// report the right length.
fn decodePlain(bytes: []const u8, mods: Modifiers, prefix: usize) Decoded {
    const b = bytes[0];
    if (b > 0x7f) return decodeUtf8(bytes, mods, prefix);

    var m = mods;
    const which = asciiKey(b, &m);
    var ev: KeyEvent = .{ .key = which, .mods = m };
    setText(&ev, bytes[0..1]);
    return ready(.{ .key = ev }, prefix + 1);
}

/// The key an ASCII byte stands for, with `mods` gaining the control the
/// terminal folded into it.
///
/// Shared with the Windows console paths, which carry the same control codes
/// in a field rather than in the stream, so that one byte means one key
/// however it arrived.
pub const asciiKey = @import("key/event.zig").asciiKey;

/// Reads one UTF-8 codepoint as a key.
fn decodeUtf8(bytes: []const u8, mods: Modifiers, prefix: usize) Decoded {
    const n = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return .{ .skip = prefix + 1 };
    // Held only when some bytes behind these finish the codepoint.
    if (bytes.len < n) return if (utf8.codepoint(bytes) == .partial) .incomplete else .{ .skip = prefix + 1 };
    const cp = utf8.decode(bytes[0..n]) catch return .{ .skip = prefix + 1 };

    var ev: KeyEvent = .{ .key = .{ .char = cp }, .mods = mods };
    setText(&ev, bytes[0..n]);
    return ready(.{ .key = ev }, prefix + n);
}

/// Records the bytes a key produced, when it produced any.
///
/// A key held with anything but shift produced a control code rather than
/// text, and a control code, C1 included, is not what the user meant to
/// type.
pub const setText = @import("key/event.zig").setText;

/// Reads a sequence introduced by `ESC`, which is every sequence there is —
/// and also alt, which terminals spell by putting an `ESC` in front of the
/// key's own bytes.
fn decodeEscape(bytes: []const u8, seen: usize, pasting: bool, report_key_up: bool, console: *win32.State) Decoded {
    // A lone ESC is both the Escape key and the start of everything else.
    // Nothing in the stream resolves that, so it waits; see KeyParser.flush.
    if (bytes.len == 1) return .incomplete;

    return switch (bytes[1]) {
        '[' => decodeCsi(bytes, seen, pasting, report_key_up, console),
        'O' => decodeSs3(bytes, seen),
        // OSC, DCS, SOS, PM and APC: a string with a terminator, framed here
        // and read by KeyParser.read before the caller receives it.
        ']', 'P', 'X', '^', '_' => decodeString(bytes, seen),
        // Two escapes running. The first is a key, because reading it as alt
        // would swallow the second one's sequence.
        seq.esc => ready(.{ .key = .{ .key = .escape } }, 1),
        // ESC, an intermediate, a final: a character set designation and its
        // kin. Framed, not read.
        0x20...0x2f => decodeShortEscape(bytes, seen),
        else => decodePlain(bytes[1..], .{ .alt = true }, 1),
    };
}

/// Whether `ESC` and `b` begin a sequence, and are alt and the key `b` when
/// nothing goes on with it.
fn introduces(b: u8) bool {
    return switch (b) {
        '[', 'O', ']', 'P', 'X', '^', '_', 0x20...0x2f => true,
        else => false,
    };
}

/// Frames `ESC`, one or more intermediates, and a final byte.
fn decodeShortEscape(bytes: []const u8, seen: usize) Decoded {
    const i = runEnd(bytes, 1, seen, 0x20, 0x2f);
    if (i >= bytes.len) return .incomplete;
    if (bytes[i] < 0x30 or bytes[i] > 0x7e) return abandoned(bytes, i);
    return ready(.{ .unhandled = bytes[0 .. i + 1] }, i + 1);
}

/// Frames a control string: `OSC`, `DCS`, `SOS`, `PM` or `APC` up to its
/// terminator, `ST` or `BEL`, as `framing.parseControlString` does.
///
/// An `ESC` that is not the start of an `ST` abandons the string, and so do
/// `CAN` and `SUB`, which is how a terminal that was interrupted mid-reply
/// does not eat what follows: what there is goes back, and reading starts
/// again at that byte.
fn decodeString(bytes: []const u8, seen: usize) Decoded {
    const string = framing.resumeControlString(bytes, seen) orelse return .incomplete;
    const len = string.len.raw();
    if (!string.terminated) return abandoned(bytes, len);
    return ready(.{ .unhandled = bytes[0..len] }, len);
}

/// The first `len` bytes of a sequence the byte after them abandoned, which
/// is read next as itself. What there is goes back framed, so none of it is
/// read as keys. A two-byte introducer alone is alt and the introducer, as
/// `KeyParser.flush` reads the same two bytes.
fn abandoned(bytes: []const u8, len: usize) Decoded {
    aegis.assert.invariant(len >= 2, "len >= 2");
    aegis.assert.invariant(len < bytes.len, "len < bytes.len");
    if (len > 2) return ready(.{ .unhandled = bytes[0..len] }, len);
    aegis.assert.invariant(introduces(bytes[1]), "introduces(bytes[1])");
    return ready(.{ .key = .{ .key = .{ .char = bytes[1] }, .mods = .{ .alt = true } } }, 2);
}

/// Reads `SS3`: `ESC O` and one final byte, with the modifier parameter some
/// terminals put between them.
fn decodeSs3(bytes: []const u8, seen: usize) Decoded {
    const i = runEnd(bytes, 2, seen, 0x30, 0x3f);
    if (i >= bytes.len) return .incomplete;
    const final = bytes[i];
    if (final < 0x40 or final > 0x7e) return abandoned(bytes, i);
    const len = i + 1;
    const whole = bytes[0..len];

    // Unlike CSI, where the modifiers are the second parameter, an SS3 that
    // carries modifiers at all carries them as its only one.
    const params = scanParams(bytes[2..i]) orelse return ready(.{ .unhandled = whole }, len);
    if (rxvtCursorKey(final)) |key| {
        if (params.count != 0) return ready(.{ .unhandled = whole }, len);
        return ready(.{ .key = .{ .key = key, .mods = .{ .ctrl = true } } }, len);
    }

    const key = ss3Key(final) orelse return ready(.{ .unhandled = whole }, len);
    var ev: KeyEvent = .{ .key = key };
    if (!applyModifiers(&ev, params, 0)) return ready(.{ .unhandled = whole }, len);

    return ready(.{ .key = ev }, len);
}

/// The key an `SS3` final byte names.
fn ss3Key(final: u8) ?Key {
    return switch (final) {
        'A' => .up,
        'B' => .down,
        'C' => .right,
        'D' => .left,
        'E' => .kp_begin,
        'F' => .end,
        'H' => .home,
        'P' => .{ .f = 1 },
        'Q' => .{ .f = 2 },
        // Unlike CSI, where R is the cursor position report, SS3 R is free.
        'R' => .{ .f = 3 },
        'S' => .{ .f = 4 },
        'M' => .kp_enter,
        'X' => .kp_equal,
        'j' => .kp_multiply,
        'k' => .kp_add,
        'l' => .kp_separator,
        'm' => .kp_subtract,
        'n' => .kp_decimal,
        'o' => .kp_divide,
        'p' => .kp_0,
        'q' => .kp_1,
        'r' => .kp_2,
        's' => .kp_3,
        't' => .kp_4,
        'u' => .kp_5,
        'v' => .kp_6,
        'w' => .kp_7,
        'x' => .kp_8,
        'y' => .kp_9,
        else => null,
    };
}

/// The arrow named by the lowercase cursor finals rxvt uses for modifiers.
fn rxvtCursorKey(final: u8) ?Key {
    return switch (final) {
        'a' => .up,
        'b' => .down,
        'c' => .right,
        'd' => .left,
        else => null,
    };
}

/// Frames a `CSI` sequence and, when it is one, reads the key out of it.
///
/// Framing and reading are separate on purpose: a sequence with a private
/// marker, an intermediate byte, or more parameters than this parser holds is
/// still a sequence whose length is known, so it comes back whole as
/// `Event.unhandled` rather than being resynchronised byte by byte.
fn decodeCsi(bytes: []const u8, seen: usize, pasting: bool, report_key_up: bool, console: *win32.State) Decoded {
    // A final immediately after CSI has no parameters to scan or copy.
    // M is deliberately absent: its three X10 fields still need framing.
    if (bytes.len > 2 and bytes[2] >= 0x40 and bytes[2] <= 0x7e) {
        if (bareCsiEvent(bytes[2])) |event| return ready(event, 3);
    }

    // The Linux virtual console spells F1 through F5 with a second `[` in
    // front of the final. Treat that byte as an intermediate here even
    // though it lies in the standard final-byte range.
    if (bytes.len > 2 and bytes[2] == '[') {
        if (bytes.len == 3) return .incomplete;
        const final = bytes[3];
        if (final < 0x40 or final > 0x7e) return abandoned(bytes, 3);
        const whole = bytes[0..4];
        const number = switch (final) {
            'A'...'E' => final - 'A' + 1,
            else => return ready(.{ .unhandled = whole }, whole.len),
        };
        return ready(.{ .key = .{ .key = .{ .f = number } } }, whole.len);
    }

    var i: usize = 2;

    // A private marker, if there is one: `<` for a mouse report, `?` for a
    // DEC private reply, `>` for a secondary attributes reply. None of them
    // is ever a key.
    var marker: u8 = 0;
    if (i < bytes.len and bytes[i] >= '<' and bytes[i] <= '?') {
        marker = bytes[i];
        i += 1;
    }
    const private = marker != 0;

    const param_start = i;
    i = runEnd(bytes, param_start, seen, 0x30, 0x3f);
    const param_end = i;

    // rxvt uses `$` as a final byte after a numbered key, although `$` is an
    // intermediate in the standard CSI grammar. Only after exactly one
    // number that names a key: anything else, such as the ANSI-mode reply
    // `CSI 4 ; 2 $ y`, keeps `$` as the intermediate it is, as do private
    // sequences, the mode replies parsed below among them.
    if (!private and param_end > param_start and i < bytes.len and bytes[i] == '$') {
        if (scanParams(bytes[param_start..param_end])) |params| {
            if (rxvtNumberedEvent('$', params)) |event| return ready(event, i + 1);
        }
    }

    i = runEnd(bytes, param_end, seen, 0x20, 0x2f);
    // A parameter byte behind an intermediate has no place in the grammar:
    // the sequence is none this parser reads, and goes on to its final byte.
    i = runEnd(bytes, i, seen, 0x20, 0x3f);
    const intermediate_end = i;

    if (i >= bytes.len) return .incomplete;
    const final = bytes[i];
    if (final < 0x40 or final > 0x7e) return abandoned(bytes, i);

    // `CSI M` with no parameters is an X10 mouse report: a button byte and
    // two coordinate bytes follow, and are part of the sequence. Framing them
    // here is what keeps a terminal left in mode 1000 without mode 1006 from
    // delivering them as three keypresses. Nothing else in the input stream
    // has a length the final byte alone does not give. The button is biased
    // past the controls in every terminal, so a control in its place is no
    // report's: it begins whatever comes next, and is not held for two more.
    // Nor does a terminal report the mouse inside a paste. A `CSI M` there was
    // pasted, and the bytes behind it may be the paste's end.
    if (!pasting and !private and final == 'M' and param_start == param_end and intermediate_end == param_end) {
        if (i + 1 < bytes.len and bytes[i + 1] < mouse.x10_bias) return abandoned(bytes, i + 1);
        const report_len = i + 1 + x10_mouse_fields;
        if (bytes.len < report_len) return .incomplete;
        return ready(.{ .unhandled = bytes[0..report_len] }, report_len);
    }

    const len = i + 1;
    const whole = bytes[0..len];

    // One private reply is an event rather than an answer to fetch: the
    // colour scheme report, which a terminal in mode 2031 sends unasked.
    // Everything else wearing a private marker is a reply to a question
    // somebody asked, and goes back whole for the parser that asked it.
    if (marker == '?' and final == 'n' and intermediate_end == param_end) {
        if (scanParams(bytes[param_start..param_end])) |params| {
            if (colorSchemeEvent(params)) |event| return ready(event, len);
        }
    }

    if (private or intermediate_end != param_end) return ready(.{ .unhandled = whole }, len);

    const params = scanParams(bytes[param_start..param_end]) orelse
        return ready(.{ .unhandled = whole }, len);

    // Win32 input mode carries its own repeat count and its own key-up half,
    // neither of which any other sequence has, so it is decoded here rather
    // than through `csiEvent`.
    if (final == '_') {
        const report = win32Event(params, console) orelse
            return ready(.{ .unhandled = whole }, len);
        const key_report = switch (report) {
            .report => |r| r,
            // Half a character: read, consumed, and not an event yet.
            .held => return .{ .skip = len },
        };
        if (key_report.event.kind == .release and !report_key_up) return .{ .skip = len };
        return .{ .ready = .{
            .event = .{ .key = key_report.event },
            .len = len,
            .repeat = key_report.repeat,
        } };
    }

    const event = csiEvent(final, params) orelse return ready(.{ .unhandled = whole }, len);
    return ready(event, len);
}

/// One key out of a win32 input mode sequence, and how many times it happened.
const Win32Report = union(enum) {
    /// A key, and how many times it happened.
    report: struct { event: KeyEvent, repeat: u16 },
    /// The sequence was read and produced no key: half a character, or a
    /// keypad digit being composed with Alt. It is consumed either way.
    held,
};

/// Reads `CSI Vk ; Sc ; Uc ; Kd ; Cs ; Rc _`, the win32 input mode encoding
/// of one console key record.
///
/// `console` is where a character that takes more than one record is held:
/// the halves of a surrogate pair, and the keypad digits of an Alt
/// composition. See `win32.State`.
///
/// Every field is optional and every one has a documented default: zero for
/// the virtual key, the scan code, the character and the key-down flag, zero
/// for the control-key state, and one for the repeat count. A field too large
/// for the record's own type is not a record this package hands back, so the
/// sequence comes out whole instead.
fn win32Event(params: Params, console: *win32.State) ?Win32Report {
    if (params.count > 6) return null;

    const vk = aegis.int.cast(u16, params.get(0, 0) orelse 0) catch return null;
    // The scan code names a position rather than a key, so it is read only to
    // be checked and then discarded.
    _ = aegis.int.cast(u16, params.get(1, 0) orelse 0) catch return null;
    const uc = aegis.int.cast(u16, params.get(2, 0) orelse 0) catch return null;
    const down = (params.get(3, 0) orelse 0) != 0;
    const state = params.get(4, 0) orelse 0;
    const repeat = aegis.int.cast(u16, params.get(5, 0) orelse 1) catch return null;

    const ev = switch (console.decode(vk, uc, state, down)) {
        .key => |ev| ev,
        .held => return .held,
        .unknown => return null,
    };
    // The count says how often a key held down repeated. One that comes up
    // comes up once, whatever its record says.
    return .{ .report = .{ .event = ev, .repeat = if (down) @max(repeat, 1) else 1 } };
}

/// The value event a CSI final names without parameters, or null.
fn bareCsiEvent(final: u8) ?Event {
    return switch (final) {
        'A', 'B', 'C', 'D', 'E', 'F', 'H', 'P', 'Q', 'S' => .{ .key = .{ .key = ss3Key(final).? } },
        'a', 'b', 'c', 'd' => .{ .key = .{ .key = rxvtCursorKey(final).?, .mods = .{ .shift = true } } },
        'Z' => .{ .key = .{ .key = .tab, .mods = .{ .shift = true } } },
        'I' => .focus_in,
        'O' => .focus_out,
        else => null,
    };
}

/// The event a parameterised CSI with no private marker stands for, or null.
fn csiEvent(final: u8, params: Params) ?Event {
    if (params.count == 0) return bareCsiEvent(final);
    switch (final) {
        'u' => return kittyEvent(params),
        '~' => return tildeEvent(params),
        '^', '@' => return rxvtNumberedEvent(final, params),
        'A', 'B', 'C', 'D', 'E', 'F', 'H', 'P', 'Q', 'S' => {
            const key = ss3Key(final).?;
            var ev: KeyEvent = .{ .key = key };
            if (!applyModifiers(&ev, params, 1)) return null;
            // The kitty encoder writes the text of these keys as it does for
            // `CSI u` and `CSI n ~`, so the three read it the same way.
            if (!fillText(&ev, params)) return null;
            return .{ .key = ev };
        },
        // Backtab, which is shift and tab spelled without a parameter.
        'Z' => {
            var ev: KeyEvent = .{ .key = .tab };
            if (!applyModifiers(&ev, params, 1)) return null;
            ev.mods.shift = true;
            return .{ .key = ev };
        },
        't' => return resizeEvent(params),
        // R is the cursor position report. A terminal that wants to send F3
        // with modifiers sends `CSI 13 ; mods ~` instead, for this reason.
        else => return null,
    }
}

/// Reads rxvt's numbered-key modifier finals: shift, control, and both.
fn rxvtNumberedEvent(final: u8, params: Params) ?Event {
    // One number and nothing after it, an empty sub-parameter (`1:`) included.
    if (params.count != 1 or params.subs[0] != 1) return null;
    const key = tildeKey(params.get(0, 0) orelse return null) orelse return null;
    const mods: Modifiers = switch (final) {
        '$' => .{ .shift = true },
        '^' => .{ .ctrl = true },
        '@' => .{ .shift = true, .ctrl = true },
        else => return null,
    };
    return .{ .key = .{ .key = key, .mods = mods } };
}

/// Reads a `CSI number ~` sequence: the numbered function and editing keys,
/// the bracketed paste markers, and xterm's `modifyOtherKeys`.
fn tildeEvent(params: Params) ?Event {
    const n = params.get(0, 0) orelse return null;
    switch (n) {
        200 => return if (params.count == 1) .paste_start else null,
        201 => return if (params.count == 1) .paste_end else null,
        // modifyOtherKeys: CSI 27 ; modifiers ; codepoint ~, which is how
        // xterm reports a key whose modified form has no control code.
        27 => {
            const cp = params.get(2, 0) orelse return null;
            const key = protocolKey(cp) orelse return null;
            var ev: KeyEvent = .{ .key = key };
            if (!applyModifiers(&ev, params, 1)) return null;
            return .{ .key = ev };
        },
        else => {
            const key = tildeKey(n) orelse return null;
            var ev: KeyEvent = .{ .key = key };
            if (!applyModifiers(&ev, params, 1)) return null;
            if (!fillText(&ev, params)) return null;
            return .{ .key = ev };
        },
    }
}

/// Reads a colour scheme report: `CSI ? 997 ; scheme n`.
///
/// Exactly two parameters, no sub-parameters, and a scheme the protocol
/// names — anything else is somebody's reply and is handed back whole.
fn colorSchemeEvent(params: Params) ?Event {
    if (params.count != 2) return null;
    if (params.get(0, 1) != null or params.get(1, 1) != null) return null;
    if (params.get(0, 0) != 997) return null;
    return switch (params.get(1, 0) orelse return null) {
        @backingInt(ColorScheme.dark) => .{ .color_scheme = .dark },
        @backingInt(ColorScheme.light) => .{ .color_scheme = .light },
        else => null,
    };
}

/// Reads an in-band resize report: `CSI 48 ; rows ; cols ; ypixels ; xpixels t`.
///
/// `CSI ... t` is the window manipulation family, and every other member of
/// it is a request a program sends or a reply to one it asked for -- read by
/// `parseWindowSize`, not here. Only the leading 48 is a report the terminal
/// sends unprompted, so that one is `Event.resize`; recognized size replies
/// come back as `Event.reply` holding `Reply.window_size`, cells included.
///
/// The two pixel parameters are optional, because a terminal that does not
/// know its pixel size omits them rather than sending zeroes.
fn resizeEvent(params: Params) ?Event {
    if (params.get(0, 0) != 48) return null;
    if (params.count < 3 or params.count > 5) return null;

    const rows = params.get(1, 0) orelse return null;
    const cols = params.get(2, 0) orelse return null;

    var resize: Resize = .{ .rows = rows, .cols = cols };
    if (params.count > 3) resize.ypixels = params.get(3, 0) orelse return null;
    if (params.count > 4) resize.xpixels = params.get(4, 0) orelse return null;
    return .{ .resize = resize };
}

/// Reads a kitty `CSI u` sequence, at every flag level the protocol defines.
///
/// The shape is `CSI key : shifted : base ; modifiers : event ; text u`, and
/// every field after the first is optional, so the same function reads a
/// terminal reporting only disambiguated escape codes and one reporting
/// alternate keys, event types and associated text all at once.
fn kittyEvent(params: Params) ?Event {
    const cp = params.get(0, 0) orelse return null;
    const key = protocolKey(cp) orelse return null;

    var ev: KeyEvent = .{ .key = key };
    if (params.get(0, 1)) |shifted| ev.shifted = codepoint(shifted) orelse return null;
    if (params.get(0, 2)) |base| ev.base = codepoint(base) orelse return null;
    if (!applyModifiers(&ev, params, 1)) return null;
    if (!fillText(&ev, params)) return null;
    return .{ .key = ev };
}

/// The key a `CSI n ~` number names.
///
/// Two numbers for home and two for end, because the VT220 and the PC
/// keyboards disagreed and terminals have sent both ever since.
fn tildeKey(n: u32) ?Key {
    return switch (n) {
        1, 7 => .home,
        2 => .insert,
        3 => .delete,
        4, 8 => .end,
        5 => .page_up,
        6 => .page_down,
        11...15 => .{ .f = @intCast(n - 10) },
        // 16 is missing from the table, as it always has been.
        17...21 => .{ .f = @intCast(n - 11) },
        23...26 => .{ .f = @intCast(n - 12) },
        // 27 is modifyOtherKeys and 30 is missing.
        28, 29 => .{ .f = @intCast(n - 13) },
        31...34 => .{ .f = @intCast(n - 14) },
        // F21 to F25 as ghostty spells them; nothing standard goes further.
        42...46 => .{ .f = @intCast(n - 21) },
        else => null,
    };
}

/// Fills in the modifiers and the event kind from parameter `index`.
///
/// Returns false for a value the protocol does not define, which makes the
/// whole sequence one this parser does not claim to have read.
fn applyModifiers(ev: *KeyEvent, params: Params, index: usize) bool {
    if (params.get(index, 0)) |value| {
        // The protocol spells the bitmask plus one, so that an unmodified key
        // can leave the parameter out and a present one is never zero.
        if (value > 256) return false;
        if (value != 0) ev.mods = Modifiers.fromBits(@intCast(value - 1));
    }
    if (params.get(index, 1)) |value| {
        ev.kind = switch (value) {
            1 => .press,
            2 => .repeat,
            3 => .release,
            else => return false,
        };
    }
    return true;
}

/// Fills in the text from `Params.text`, whose sub-parameters are the
/// codepoints the key produced, however many there are.
///
/// Text past `KeyEvent.text_capacity` is dropped at a codepoint boundary
/// rather than cutting one in half, so `KeyEvent.text` is always valid UTF-8.
/// The protocol has no control codes in it, and one that is there is left out.
fn fillText(ev: *KeyEvent, params: Params) bool {
    var fields = std.mem.splitScalar(u8, params.text, ':');
    while (fields.next()) |field| {
        // `scanParams` read every number here, so what is not one is empty.
        const scan = seq.scanInt(u32, field) orelse continue;
        const cp = codepoint(scan.value) orelse return false;
        var scratch: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &scratch) catch return false;
        if (strings.hasControl(scratch[0..n])) continue;
        if (@as(usize, ev.text_len) + n > KeyEvent.text_capacity) break;
        @memcpy(ev.text_buffer[ev.text_len..][0..n], scratch[0..n]);
        ev.text_len += @intCast(n);
    }
    return true;
}

//=========================================================================
// CSI parameters.
//=========================================================================

/// How many bytes follow `CSI M` in an X10 mouse report: a button and two
/// coordinates.
///
/// They are framed but not decoded here -- `parseMouseX10` reads them -- and
/// framing them is not optional: a parser that stopped at the `M` would hand
/// the next three to the key decoder. A coordinate may be any byte, since a
/// terminal past column 223 sends one that has wrapped or been cut off (xterm
/// a zero, the Linux console whatever the sum leaves, an `ESC` at one column); the
/// button never needs that room, so it is never below `mouse.x10_bias`.
const x10_mouse_fields = 3;

/// The most parameters a sequence may carry and still be one this parser
/// reads. Three is all any keyboard protocol uses.
const max_params = 8;

/// The most sub-parameters kept of one parameter, and the most one may
/// carry unless it is the text. Three is all the key field uses.
const max_subparams = 4;

/// The parameter that holds the text a key typed: one sub-parameter for each
/// codepoint, and as many as the text has.
const text_param = 2;

/// The numbers between `CSI` and the final byte, split on `;` and then on
/// `:`, with a missing number kept as null rather than as a zero — because
/// `CSI ; 5 A` and `CSI 0 ; 5 A` are not the same sequence.
const Params = struct {
    // Only entries below count and subs are read. Initialize each as it
    // arrives, including an omitted number, rather than clearing all slots.
    values: [max_params][max_subparams]?u32 = undefined,
    subs: [max_params]u8 = undefined,
    count: u8 = 0,
    /// The bytes of parameter `text_param`, which may have more
    /// sub-parameters than `values` keeps. Borrowed.
    text: []const u8 = "",

    /// Sub-parameter `j` of parameter `i`, or null when either is absent.
    fn get(p: Params, i: usize, j: usize) ?u32 {
        if (i >= p.count) return null;
        if (j >= p.subs[i]) return null;
        return p.values[i][j];
    }
};

/// Splits a parameter string, or returns null when it does not fit — too many
/// parameters, too many sub-parameters outside the text, a number too large
/// for a `u32`, or a byte that is neither a digit nor a separator.
fn scanParams(bytes: []const u8) ?Params {
    var params: Params = .{};
    if (bytes.len == 0) return params;

    var i: usize = 0;
    var j: usize = 0;
    params.count = 1;
    params.subs[0] = 1;
    params.values[0][0] = null;

    var rest = bytes;
    // `rest` as it was at the front of parameter `i`.
    var field = bytes;
    while (rest.len != 0) {
        switch (rest[0]) {
            ';' => {
                if (i == text_param) params.text = field[0 .. field.len - rest.len];
                i += 1;
                if (i >= max_params) return null;
                j = 0;
                params.count = @intCast(i + 1);
                params.subs[i] = 1;
                params.values[i][0] = null;
                rest = rest[1..];
                field = rest;
            },
            ':' => {
                j += 1;
                if (j < max_subparams) {
                    params.subs[i] = @intCast(j + 1);
                    params.values[i][j] = null;
                } else if (i != text_param) return null;
                rest = rest[1..];
            },
            '0'...'9' => {
                const scan = seq.scanInt(u32, rest) orelse return null;
                if (j < max_subparams) params.values[i][j] = scan.value;
                rest = rest[scan.len..];
            },
            else => return null,
        }
    }
    if (i == text_param) params.text = field;
    return params;
}

//=========================================================================
// Tests.
//=========================================================================

/// Everything `bytes` decodes to in one feed, for a test that does not care
/// about how the reads were split.
///
/// The parser dies with the call, so an event that borrows its buffer --
/// `unhandled`, `text` -- is dangling by the time this returns. Tests for
/// those use `expectUnhandled` and `expectRun` instead.
fn collect(bytes: []const u8, out: []Event) []Event {
    var storage: [KeyParser.min_buffer]u8 = undefined;
    var parser: KeyParser = .init(&storage);
    var events = parser.feed(bytes);
    var n: usize = 0;
    while (events.next()) |event| : (n += 1) out[n] = event;
    return out[0..n];
}

/// The one event `bytes` decodes to, or null when it decodes to none or to
/// more than one.
fn one(bytes: []const u8) ?Event {
    var buffer: [8]Event = undefined;
    const events = collect(bytes, &buffer);
    if (events.len != 1) return null;
    return events[0];
}

/// The one key `bytes` decodes to.
fn oneKey(bytes: []const u8) ?KeyEvent {
    const event = one(bytes) orelse return null;
    return switch (event) {
        .key => |ev| ev,
        else => null,
    };
}

/// Asserts that `bytes` is framed whole and handed back undecoded.
///
/// Checked while the parser still holds it, because an unhandled event
/// borrows the parser's buffer and only until the next call -- which is the
/// contract, and worth a test helper that keeps to it.
fn expectUnhandled(bytes: []const u8) !void {
    var storage: [KeyParser.min_buffer]u8 = undefined;
    var parser: KeyParser = .init(&storage);
    var events = parser.feed(bytes);
    const first = events.next() orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings(bytes, first.unhandled);
    try std.testing.expectEqual(@as(?Event, null), events.next());
}

/// Asserts that `bytes` is framed whole and read as a reply of `tag`.
fn expectReply(bytes: []const u8, tag: std.meta.Tag(replies.Reply)) !void {
    var storage: [KeyParser.min_buffer]u8 = undefined;
    var parser: KeyParser = .init(&storage);
    var events = parser.feed(bytes);
    const first = events.next() orelse return error.TestExpectedEqual;
    try std.testing.expectEqual(tag, std.meta.activeTag(first.reply));
    try std.testing.expectEqual(@as(?Event, null), events.next());
    try std.testing.expectEqual(@as(usize, 0), parser.pending().len);
}

/// The one mouse report `bytes` is framed and read as.
fn oneMouse(bytes: []const u8) !mouse.MouseEvent {
    var buffer: [8]Event = undefined;
    const events = collect(bytes, &buffer);
    if (events.len != 1) return error.TestExpectedEqual;
    return events[0].mouse;
}

test "a printable byte is a character, and carries itself as text" {
    const ev = oneKey("a").?;
    try std.testing.expectEqual(Key{ .char = 'a' }, ev.key);
    try std.testing.expectEqual(Modifiers{}, ev.mods);
    try std.testing.expectEqual(Kind.press, ev.kind);
    try std.testing.expectEqualStrings("a", ev.text());
}

/// Asserts that `bytes` decodes to one text run holding exactly `run`.
///
/// Checked while the parser still holds it, for the reason `expectUnhandled`
/// is written the same way: a run borrows the parser's buffer, and only
/// until the next call.
fn expectRun(bytes: []const u8, run: []const u8) !void {
    var storage: [KeyParser.min_buffer]u8 = undefined;
    var parser: KeyParser = .init(&storage);
    var events = parser.feed(bytes);
    const first = events.next() orelse return error.TestExpectedEqual;
    try std.testing.expectEqualStrings(run, first.text);
}

test "a run of text is one event, and one codepoint is a key" {
    try expectRun("hi!", "hi!");

    var buffer: [8]Event = undefined;
    const alone = collect("h", &buffer);
    try std.testing.expectEqual(@as(usize, 1), alone.len);
    try std.testing.expectEqual(Key{ .char = 'h' }, alone[0].key.key);
}

test "a run stops at the first thing that is not text" {
    var storage: [KeyParser.min_buffer]u8 = undefined;

    var controlled: KeyParser = .init(&storage);
    var control_events = controlled.feed("hi\x01");
    try std.testing.expectEqualStrings("hi", control_events.next().?.text);
    const ctrl_a = control_events.next().?.key;
    try std.testing.expectEqual(Key{ .char = 'a' }, ctrl_a.key);
    try std.testing.expect(ctrl_a.mods.ctrl);

    var introduced: KeyParser = .init(&storage);
    var sequence_events = introduced.feed("hi\x1b[A");
    try std.testing.expectEqualStrings("hi", sequence_events.next().?.text);
    try std.testing.expectEqual(Key.up, sequence_events.next().?.key.key);

    var deleted: KeyParser = .init(&storage);
    var delete_events = deleted.feed("hi\x7f");
    try std.testing.expectEqualStrings("hi", delete_events.next().?.text);
    try std.testing.expectEqual(Key.backspace, delete_events.next().?.key.key);
}

test "a run is UTF-8, and never cuts a codepoint in half" {
    try expectRun("a\u{e9}\u{4e2d}\u{1f642}", "a\u{e9}\u{4e2d}\u{1f642}");

    // A codepoint split across two reads is held, and the run that follows
    // is the whole of it.
    var storage: [KeyParser.min_buffer]u8 = undefined;
    var parser: KeyParser = .init(&storage);
    var first = parser.feed("ab\xf0\x9f");
    try std.testing.expectEqualStrings("ab", first.next().?.text);
    try std.testing.expectEqual(@as(?Event, null), first.next());

    var second = parser.feed("\x99\x82cd");
    try std.testing.expectEqualStrings("\u{1f642}cd", second.next().?.text);
    try std.testing.expectEqual(@as(?Event, null), second.next());
}

test "a run borrows from the parser's buffer, not from the caller's bytes" {
    var storage: [KeyParser.min_buffer]u8 = undefined;
    var parser: KeyParser = .init(&storage);

    var events = parser.feed("hello");
    const run = events.next().?.text;
    try std.testing.expect(@intFromPtr(run.ptr) >= @intFromPtr(&storage));
    try std.testing.expect(
        @intFromPtr(run.ptr) + run.len <= @intFromPtr(&storage) + storage.len,
    );
}

test "text outside ASCII decodes as one codepoint and keeps its bytes" {
    const ev = oneKey("é").?;
    try std.testing.expectEqual(Key{ .char = 0xe9 }, ev.key);
    try std.testing.expectEqualStrings("é", ev.text());

    const emoji = oneKey("🙂").?;
    try std.testing.expectEqual(Key{ .char = 0x1f642 }, emoji.key);
    try std.testing.expectEqualStrings("🙂", emoji.text());
}

test "the C0 controls are the keys they have always been" {
    const cases = [_]struct { bytes: []const u8, key: Key, ctrl: bool }{
        .{ .bytes = "\x00", .key = .{ .char = ' ' }, .ctrl = true },
        .{ .bytes = "\x01", .key = .{ .char = 'a' }, .ctrl = true },
        .{ .bytes = "\x1a", .key = .{ .char = 'z' }, .ctrl = true },
        .{ .bytes = "\x08", .key = .backspace, .ctrl = true },
        .{ .bytes = "\x09", .key = .tab, .ctrl = false },
        .{ .bytes = "\x0a", .key = .enter, .ctrl = false },
        .{ .bytes = "\x0d", .key = .enter, .ctrl = false },
        .{ .bytes = "\x1c", .key = .{ .char = '\\' }, .ctrl = true },
        .{ .bytes = "\x1d", .key = .{ .char = ']' }, .ctrl = true },
        .{ .bytes = "\x1e", .key = .{ .char = '^' }, .ctrl = true },
        .{ .bytes = "\x1f", .key = .{ .char = '_' }, .ctrl = true },
        .{ .bytes = "\x7f", .key = .backspace, .ctrl = false },
    };
    for (cases) |case| {
        const ev = oneKey(case.bytes).?;
        try std.testing.expectEqual(case.key, ev.key);
        try std.testing.expectEqual(case.ctrl, ev.mods.ctrl);
        // A control code is not text the user meant to type.
        try std.testing.expectEqualStrings("", ev.text());
    }
}

test "an escape in front of a key is alt, and carries no text" {
    const ev = oneKey("\x1ba").?;
    try std.testing.expectEqual(Key{ .char = 'a' }, ev.key);
    try std.testing.expect(ev.mods.alt);
    try std.testing.expectEqualStrings("", ev.text());

    const both = oneKey("\x1b\x01").?;
    try std.testing.expectEqual(Key{ .char = 'a' }, both.key);
    try std.testing.expect(both.mods.alt and both.mods.ctrl);
}

test "two escapes running are an Escape key and then whatever follows" {
    var buffer: [8]Event = undefined;
    const events = collect("\x1b\x1b[A", &buffer);
    try std.testing.expectEqual(@as(usize, 2), events.len);
    try std.testing.expectEqual(Key.escape, events[0].key.key);
    try std.testing.expectEqual(Key.up, events[1].key.key);
}

test "the legacy arrows decode in both their spellings" {
    const cases = [_]struct { bytes: []const u8, key: Key }{
        .{ .bytes = "\x1b[A", .key = .up },
        .{ .bytes = "\x1b[B", .key = .down },
        .{ .bytes = "\x1b[C", .key = .right },
        .{ .bytes = "\x1b[D", .key = .left },
        .{ .bytes = "\x1b[E", .key = .kp_begin },
        .{ .bytes = "\x1b[F", .key = .end },
        .{ .bytes = "\x1b[H", .key = .home },
        .{ .bytes = "\x1bOA", .key = .up },
        .{ .bytes = "\x1bOB", .key = .down },
        .{ .bytes = "\x1bOC", .key = .right },
        .{ .bytes = "\x1bOD", .key = .left },
        .{ .bytes = "\x1bOH", .key = .home },
        .{ .bytes = "\x1bOF", .key = .end },
    };
    for (cases) |case| {
        const ev = oneKey(case.bytes).?;
        try std.testing.expectEqual(case.key, ev.key);
        try std.testing.expectEqual(Modifiers{}, ev.mods);
    }
}

test "SS3 covers the four low function keys and the keypad" {
    const cases = [_]struct { bytes: []const u8, key: Key }{
        .{ .bytes = "\x1bOP", .key = .{ .f = 1 } },
        .{ .bytes = "\x1bOQ", .key = .{ .f = 2 } },
        .{ .bytes = "\x1bOR", .key = .{ .f = 3 } },
        .{ .bytes = "\x1bOS", .key = .{ .f = 4 } },
        .{ .bytes = "\x1bOM", .key = .kp_enter },
        .{ .bytes = "\x1bOX", .key = .kp_equal },
        .{ .bytes = "\x1bOj", .key = .kp_multiply },
        .{ .bytes = "\x1bOk", .key = .kp_add },
        .{ .bytes = "\x1bOl", .key = .kp_separator },
        .{ .bytes = "\x1bOm", .key = .kp_subtract },
        .{ .bytes = "\x1bOn", .key = .kp_decimal },
        .{ .bytes = "\x1bOo", .key = .kp_divide },
        .{ .bytes = "\x1bOp", .key = .kp_0 },
        .{ .bytes = "\x1bOy", .key = .kp_9 },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.key, oneKey(case.bytes).?.key);
    }
}

test "the Linux console function keys decode from their double bracket form" {
    const cases = [_][]const u8{
        "\x1b[[A",
        "\x1b[[B",
        "\x1b[[C",
        "\x1b[[D",
        "\x1b[[E",
    };
    for (cases, 1..) |bytes, number| {
        const ev = oneKey(bytes).?;
        try std.testing.expectEqual(Key{ .f = @intCast(number) }, ev.key);
        try std.testing.expectEqual(Modifiers{}, ev.mods);
        try std.testing.expectEqualStrings("", ev.text());
    }
}

test "an SS3 with a parameter carries modifiers in it" {
    const ev = oneKey("\x1bO5A").?;
    try std.testing.expectEqual(Key.up, ev.key);
    try std.testing.expect(ev.mods.ctrl);
}

test "the numbered keys decode from their CSI tilde form" {
    const cases = [_]struct { bytes: []const u8, key: Key }{
        .{ .bytes = "\x1b[1~", .key = .home },
        .{ .bytes = "\x1b[2~", .key = .insert },
        .{ .bytes = "\x1b[3~", .key = .delete },
        .{ .bytes = "\x1b[4~", .key = .end },
        .{ .bytes = "\x1b[5~", .key = .page_up },
        .{ .bytes = "\x1b[6~", .key = .page_down },
        .{ .bytes = "\x1b[7~", .key = .home },
        .{ .bytes = "\x1b[8~", .key = .end },
        .{ .bytes = "\x1b[11~", .key = .{ .f = 1 } },
        .{ .bytes = "\x1b[15~", .key = .{ .f = 5 } },
        .{ .bytes = "\x1b[17~", .key = .{ .f = 6 } },
        .{ .bytes = "\x1b[21~", .key = .{ .f = 10 } },
        .{ .bytes = "\x1b[23~", .key = .{ .f = 11 } },
        .{ .bytes = "\x1b[26~", .key = .{ .f = 14 } },
        .{ .bytes = "\x1b[28~", .key = .{ .f = 15 } },
        .{ .bytes = "\x1b[29~", .key = .{ .f = 16 } },
        .{ .bytes = "\x1b[31~", .key = .{ .f = 17 } },
        .{ .bytes = "\x1b[34~", .key = .{ .f = 20 } },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.key, oneKey(case.bytes).?.key);
    }
}

test "the numbered keys past F20 decode from the form ghostty sends" {
    const cases = [_]struct { bytes: []const u8, key: Key }{
        .{ .bytes = "\x1b[42~", .key = .{ .f = 21 } },
        .{ .bytes = "\x1b[43~", .key = .{ .f = 22 } },
        .{ .bytes = "\x1b[44~", .key = .{ .f = 23 } },
        .{ .bytes = "\x1b[45~", .key = .{ .f = 24 } },
        .{ .bytes = "\x1b[46;5~", .key = .{ .f = 25 } },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.key, oneKey(case.bytes).?.key);
    }
}

test "rxvt modifier finals decode numbered editing keys" {
    const cases = [_]struct { bytes: []const u8, key: Key, mods: Modifiers }{
        .{ .bytes = "\x1b[2$", .key = .insert, .mods = .{ .shift = true } },
        .{ .bytes = "\x1b[5^", .key = .page_up, .mods = .{ .ctrl = true } },
        .{
            .bytes = "\x1b[3@",
            .key = .delete,
            .mods = .{ .shift = true, .ctrl = true },
        },
    };
    for (cases) |case| {
        const ev = oneKey(case.bytes).?;
        try std.testing.expectEqual(case.key, ev.key);
        try std.testing.expectEqual(case.mods, ev.mods);
    }
}

test "rxvt modifier finals decode numbered function keys" {
    const cases = [_]struct { bytes: []const u8, key: Key, mods: Modifiers }{
        .{ .bytes = "\x1b[23$", .key = .{ .f = 11 }, .mods = .{ .shift = true } },
        .{ .bytes = "\x1b[11^", .key = .{ .f = 1 }, .mods = .{ .ctrl = true } },
        .{
            .bytes = "\x1b[23@",
            .key = .{ .f = 11 },
            .mods = .{ .shift = true, .ctrl = true },
        },
    };
    for (cases) |case| {
        const ev = oneKey(case.bytes).?;
        try std.testing.expectEqual(case.key, ev.key);
        try std.testing.expectEqual(case.mods, ev.mods);
    }
}

test "a dollar intermediate after anything but one numbered key frames to its final" {
    // An ANSI-mode DECRPM reply, `CSI Ps ; Pm $ y`: two parameters, so not
    // rxvt's shifted key, and the `y` is its final, not a keypress.
    try expectUnhandled("\x1b[4;2$y");
    try expectUnhandled("\x1b[12;1$y");
    // A lone number no key answers to, and a key number with a
    // sub-parameter, are not rxvt's either.
    try expectUnhandled("\x1b[9$y");
    try expectUnhandled("\x1b[2:1$y");
}

test "an introducer abandoned for a control is an alt key, as flush reads it" {
    for (" !\"#$%&'()*+,-./[O") |introducer| {
        var buffer: [4]Event = undefined;
        const events = collect(&.{ seq.esc, introducer, '\r' }, &buffer);
        try std.testing.expectEqual(@as(usize, 2), events.len);
        try std.testing.expectEqual(Key{ .char = introducer }, events[0].key.key);
        try std.testing.expectEqual(Modifiers{ .alt = true }, events[0].key.mods);
        try std.testing.expectEqual(Key.enter, events[1].key.key);
    }
    // A control string goes on past a carriage return; CAN and an ESC that
    // is no ST abandon it.
    for ("]PX^_") |introducer| {
        var buffer: [4]Event = undefined;
        const cancelled = collect(&.{ seq.esc, introducer, 0x18 }, &buffer);
        try std.testing.expectEqual(@as(usize, 2), cancelled.len);
        try std.testing.expectEqual(Key{ .char = introducer }, cancelled[0].key.key);
        try std.testing.expectEqual(Modifiers{ .alt = true }, cancelled[0].key.mods);
        try std.testing.expectEqual(Key{ .char = 'x' }, cancelled[1].key.key);

        const cut = collect(&.{ seq.esc, introducer, seq.esc, '[', 'A' }, &buffer);
        try std.testing.expectEqual(@as(usize, 2), cut.len);
        try std.testing.expectEqual(Key{ .char = introducer }, cut[0].key.key);
        try std.testing.expectEqual(Key.up, cut[1].key.key);
    }
}

test "rxvt lowercase cursor finals decode shift and control arrows" {
    const cases = [_]struct { bytes: []const u8, key: Key, mods: Modifiers }{
        .{ .bytes = "\x1b[a", .key = .up, .mods = .{ .shift = true } },
        .{ .bytes = "\x1b[b", .key = .down, .mods = .{ .shift = true } },
        .{ .bytes = "\x1b[c", .key = .right, .mods = .{ .shift = true } },
        .{ .bytes = "\x1b[d", .key = .left, .mods = .{ .shift = true } },
        .{ .bytes = "\x1bOa", .key = .up, .mods = .{ .ctrl = true } },
        .{ .bytes = "\x1bOb", .key = .down, .mods = .{ .ctrl = true } },
        .{ .bytes = "\x1bOc", .key = .right, .mods = .{ .ctrl = true } },
        .{ .bytes = "\x1bOd", .key = .left, .mods = .{ .ctrl = true } },
    };
    for (cases) |case| {
        const ev = oneKey(case.bytes).?;
        try std.testing.expectEqual(case.key, ev.key);
        try std.testing.expectEqual(case.mods, ev.mods);
    }
}

test "the gaps in the numbered table are not keys" {
    const gaps = [_][]const u8{ "\x1b[0~", "\x1b[9~", "\x1b[10~", "\x1b[16~", "\x1b[22~", "\x1b[30~", "\x1b[35~" };
    for (gaps) |bytes| try expectUnhandled(bytes);
}

test "every legacy modifier parameter decodes to its modifiers" {
    // The parameter is the bitmask plus one, which is why 2 is shift alone
    // and 8 is control and alt and shift together.
    const cases = [_]struct { param: []const u8, mods: Modifiers }{
        .{ .param = "2", .mods = .{ .shift = true } },
        .{ .param = "3", .mods = .{ .alt = true } },
        .{ .param = "4", .mods = .{ .shift = true, .alt = true } },
        .{ .param = "5", .mods = .{ .ctrl = true } },
        .{ .param = "6", .mods = .{ .shift = true, .ctrl = true } },
        .{ .param = "7", .mods = .{ .alt = true, .ctrl = true } },
        .{ .param = "8", .mods = .{ .shift = true, .alt = true, .ctrl = true } },
        .{ .param = "9", .mods = .{ .super = true } },
        .{ .param = "129", .mods = .{ .num_lock = true } },
    };
    var buffer: [32]u8 = undefined;
    for (cases) |case| {
        const arrow = try std.mem.print(&buffer, "\x1b[1;{s}A", .{case.param});
        try std.testing.expectEqual(case.mods, oneKey(arrow).?.mods);
    }
    for (cases) |case| {
        const del = try std.mem.print(&buffer, "\x1b[3;{s}~", .{case.param});
        const ev = oneKey(del).?;
        try std.testing.expectEqual(Key.delete, ev.key);
        try std.testing.expectEqual(case.mods, ev.mods);
    }
}

test "backtab is shift and tab however it is spelled" {
    try std.testing.expectEqual(Key.tab, oneKey("\x1b[Z").?.key);
    try std.testing.expect(oneKey("\x1b[Z").?.mods.shift);

    const kitty = oneKey("\x1b[9;2u").?;
    try std.testing.expectEqual(Key.tab, kitty.key);
    try std.testing.expect(kitty.mods.shift);
}

test "modifyOtherKeys reports a key as a codepoint and a modifier" {
    // Control and tab, which has no control code of its own.
    const tab = oneKey("\x1b[27;5;9~").?;
    try std.testing.expectEqual(Key.tab, tab.key);
    try std.testing.expect(tab.mods.ctrl);

    const escape = oneKey("\x1b[27;3;27~").?;
    try std.testing.expectEqual(Key.escape, escape.key);
    try std.testing.expect(escape.mods.alt);

    const letter = oneKey("\x1b[27;6;97~").?;
    try std.testing.expectEqual(Key{ .char = 'a' }, letter.key);
    try std.testing.expect(letter.mods.shift and letter.mods.ctrl);
}

test "a kitty sequence at the first flag level is a codepoint and nothing else" {
    const ev = oneKey("\x1b[97u").?;
    try std.testing.expectEqual(Key{ .char = 'a' }, ev.key);
    try std.testing.expectEqual(Modifiers{}, ev.mods);
    try std.testing.expectEqual(Kind.press, ev.kind);
    try std.testing.expectEqual(@as(?u21, null), ev.shifted);
    // The terminal did not say what the key produced, so neither does this.
    try std.testing.expectEqualStrings("", ev.text());
}

test "kitty spells escape, enter, tab and backspace as their control codes" {
    try std.testing.expectEqual(Key.escape, oneKey("\x1b[27u").?.key);
    try std.testing.expectEqual(Key.enter, oneKey("\x1b[13u").?.key);
    try std.testing.expectEqual(Key.tab, oneKey("\x1b[9u").?.key);
    try std.testing.expectEqual(Key.backspace, oneKey("\x1b[127u").?.key);
}

test "kitty event types decode to press, repeat and release" {
    const cases = [_]struct { bytes: []const u8, kind: Kind }{
        .{ .bytes = "\x1b[97;1:1u", .kind = .press },
        .{ .bytes = "\x1b[97;1:2u", .kind = .repeat },
        .{ .bytes = "\x1b[97;1:3u", .kind = .release },
        // No event type at all still means a press.
        .{ .bytes = "\x1b[97;1u", .kind = .press },
        .{ .bytes = "\x1b[97u", .kind = .press },
    };
    for (cases) |case| {
        try std.testing.expectEqual(case.kind, oneKey(case.bytes).?.kind);
    }
    // A release with modifiers, which is the form a terminal actually sends.
    const ev = oneKey("\x1b[97;5:3u").?;
    try std.testing.expectEqual(Kind.release, ev.kind);
    try std.testing.expect(ev.mods.ctrl);
}

test "kitty alternate keys arrive beside the key itself" {
    // Shift and A: the key is a, the shifted form is A, the base layout key
    // is a. The text is what the terminal says it produced.
    const ev = oneKey("\x1b[97:65:97;2;65u").?;
    try std.testing.expectEqual(Key{ .char = 'a' }, ev.key);
    try std.testing.expectEqual(@as(?u21, 'A'), ev.shifted);
    try std.testing.expectEqual(@as(?u21, 'a'), ev.base);
    try std.testing.expect(ev.mods.shift);
    try std.testing.expectEqualStrings("A", ev.text());
}

test "a C1 control is a key with no text, in a run and in associated text" {
    var storage: [KeyParser.min_buffer]u8 = undefined;
    var parser: KeyParser = .init(&storage);
    var events = parser.feed("ab\u{9b}2J\x1b[97;;97:155:27:98u");
    try std.testing.expectEqualStrings("ab", events.next().?.text);
    try std.testing.expectEqualDeep(Event{ .key = .{ .key = .{ .char = 0x9b } } }, events.next().?);
    try std.testing.expectEqualStrings("2J", events.next().?.text);
    try std.testing.expectEqualStrings("ab", events.next().?.key.text());
    try std.testing.expectEqual(@as(?Event, null), events.next());
}

test "kitty associated text carries every codepoint it names" {
    try std.testing.expectEqualStrings("a", oneKey("\x1b[97;;97u").?.text());
    try std.testing.expectEqualStrings("ab", oneKey("\x1b[97;;97:98u").?.text());
    // Outside ASCII, so the text is longer than the number of codepoints.
    try std.testing.expectEqualStrings("é", oneKey("\x1b[233;;233u").?.text());
    try std.testing.expectEqualStrings("🙂", oneKey("\x1b[97;;128578u").?.text());
}

test "associated text of more than four codepoints is read whole, up to the capacity" {
    const letters = oneKey("\x1b[97;;97:98:99:100:101u").?;
    try std.testing.expectEqual(Key{ .char = 'a' }, letters.key);
    try std.testing.expectEqualStrings("abcde", letters.text());

    // A conjunct one key types, as the encoder writes it.
    const conjunct: KeyEvent = .typed("\u{915}\u{94d}\u{937}\u{94d}\u{92e}", .{});
    try std.testing.expectEqual(@as(usize, 15), conjunct.text().len);
    var buffer: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try key_encode.encodeKey(&w, conjunct, every_flag);
    try std.testing.expectEqual(conjunct, oneKey(w.buffered()).?);

    // Seventeen letters, one more than an event holds.
    const long = oneKey("\x1b[97;;97" ++ corpus.repeat(":98", 15) ++ ":99u").?;
    try std.testing.expectEqualStrings("a" ++ corpus.repeat("b", 15), long.text());

    // The other fields still hold no more than they use.
    try expectUnhandled("\x1b[97:1:2:3:4u");
}

test "the longest key whose text an event holds fits the smallest buffer" {
    const long = "\x1b[1114111:1114110:1114109;256:3;126" ++ corpus.repeat(":126", KeyEvent.text_capacity - 1) ++ ";2147483647u";
    try std.testing.expectEqual(@as(usize, KeyParser.min_buffer), long.len);
    // Whole, and a byte at a time.
    for ([_]usize{ long.len, 1 }) |read| {
        var storage: [KeyParser.min_buffer]u8 = undefined;
        var parser: KeyParser = .init(&storage);
        var found: ?KeyEvent = null;
        var offset: usize = 0;
        while (offset < long.len) : (offset += read) {
            var events = parser.feed(long[offset..][0..read]);
            while (events.next()) |event| {
                try std.testing.expectEqual(@as(?KeyEvent, null), found);
                found = event.key;
            }
        }
        const ev = found.?;
        try std.testing.expectEqual(Key{ .char = 0x10ffff }, ev.key);
        try std.testing.expectEqual(@as(?u21, 0x10fffe), ev.shifted);
        try std.testing.expectEqual(@as(?u21, 0x10fffd), ev.base);
        try std.testing.expectEqual(Modifiers.fromBits(255), ev.mods);
        try std.testing.expectEqual(Kind.release, ev.kind);
        try std.testing.expectEqualStrings(corpus.repeat("~", KeyEvent.text_capacity), ev.text());
        try std.testing.expectEqual(@as(usize, 0), parser.pending().len);
    }
}

test "text of any codepoints an event holds takes no more room than letters do" {
    // The widest number of each length in UTF-8, and how many an event holds.
    for ([_]u21{ 0x7e, 0x7ff, 0xffff, 0x10ffff }) |cp| {
        const bytes: usize = try std.unicode.utf8CodepointSequenceLength(cp);
        const held = KeyEvent.text_capacity / bytes;
        try std.testing.expect(held * std.fmt.count(":{d}", .{cp}) <= KeyEvent.text_capacity * ":126".len);
    }
}

test "associated text is read from the arrow, home and end finals as it is from CSI u and CSI n ~" {
    try std.testing.expectEqualStrings("a", oneKey("\x1b[1;6;97H").?.text());
    try std.testing.expectEqualStrings("ab", oneKey("\x1b[1;1;97:98A").?.text());
    try std.testing.expectEqualStrings("a", oneKey("\x1b[7;6;97~").?.text());
}

test "kitty text longer than the capacity stops at a codepoint boundary" {
    // Four four-byte codepoints is exactly the capacity.
    const full = oneKey("\x1b[97;;128578:128578:128578:128578u").?;
    try std.testing.expectEqual(@as(u8, 16), full.text_len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(full.text()));
}

test "every kitty functional codepoint this package names decodes" {
    const cases = [_]struct { cp: u32, key: Key }{
        .{ .cp = 57358, .key = .caps_lock },
        .{ .cp = 57363, .key = .menu },
        .{ .cp = 57376, .key = .{ .f = 13 } },
        .{ .cp = 57398, .key = .{ .f = 35 } },
        .{ .cp = 57399, .key = .kp_0 },
        .{ .cp = 57408, .key = .kp_9 },
        .{ .cp = 57414, .key = .kp_enter },
        .{ .cp = 57427, .key = .kp_begin },
        .{ .cp = 57428, .key = .media_play },
        .{ .cp = 57440, .key = .mute_volume },
        .{ .cp = 57441, .key = .left_shift },
        .{ .cp = 57452, .key = .right_meta },
        .{ .cp = 57454, .key = .iso_level5_shift },
    };
    var buffer: [32]u8 = undefined;
    for (cases) |case| {
        const bytes = try std.mem.print(&buffer, "\x1b[{d}u", .{case.cp});
        try std.testing.expectEqual(case.key, oneKey(bytes).?.key);
    }
}

test "an unassigned codepoint in the protocol's own block is not invented" {
    try expectUnhandled("\x1b[57344u");
}

test "bracketed paste and focus arrive as their own events" {
    try std.testing.expectEqual(Event.paste_start, one("\x1b[200~").?);
    try std.testing.expectEqual(Event.paste_end, one("\x1b[201~").?);
    try std.testing.expectEqual(Event.focus_in, one("\x1b[I").?);
    try std.testing.expectEqual(Event.focus_out, one("\x1b[O").?);
}

test "a paste is a start, the text as one run, and an end" {
    var storage: [KeyParser.min_buffer]u8 = undefined;
    var parser: KeyParser = .init(&storage);
    var events = parser.feed("\x1b[200~hi there\x1b[201~");

    try std.testing.expectEqual(Event.paste_start, events.next().?);
    try std.testing.expectEqualStrings("hi there", events.next().?.text);
    try std.testing.expectEqual(Event.paste_end, events.next().?);
    try std.testing.expectEqual(@as(?Event, null), events.next());
}

test "a reply is framed whole and read as the answer it is" {
    const cases = [_]struct { bytes: []const u8, tag: std.meta.Tag(replies.Reply) }{
        .{ .bytes = "\x1b[?2026;1$y", .tag = .mode },
        .{ .bytes = "\x1b[12;40R", .tag = .cursor_position },
        .{ .bytes = "\x1b[?12;40;1R", .tag = .extended_cursor_position },
        .{ .bytes = "\x1b[?1u", .tag = .kitty_keyboard },
        .{ .bytes = "\x1b[?62;1;6c", .tag = .device_attributes },
        .{ .bytes = "\x1b[>0;276;0c", .tag = .secondary_device_attributes },
        .{ .bytes = "\x1b]52;c;aGk=\x1b\\", .tag = .clipboard },
        .{ .bytes = "\x1b]11;rgb:0000/0000/0000\x1b\\", .tag = .color },
        .{ .bytes = "\x1bP>|xterm(390)\x1b\\", .tag = .version },
        .{ .bytes = "\x1bP1+r436f=323536\x1b\\", .tag = .capability },
        .{ .bytes = "\x1bP0+r436f\x1b\\", .tag = .capability },
        .{ .bytes = "\x1b_Gi=31;OK\x1b\\", .tag = .graphics },
    };
    for (cases) |case| try expectReply(case.bytes, case.tag);
}

test "a mouse report is framed whole and read" {
    const sgr = try oneMouse("\x1b[<0;40;12M");
    try std.testing.expectEqual(@as(u32, 40), sgr.x);
    try std.testing.expectEqual(@as(u32, 12), sgr.y);
    try std.testing.expect(sgr.press and !sgr.pixels);
    // Both fields carry their value plus 32.
    const rxvt = try oneMouse("\x1b[32;72;44M");
    try std.testing.expectEqual(@as(u32, 40), rxvt.x);
    try std.testing.expectEqual(@as(u32, 12), rxvt.y);
}

test "a report in pixels is marked so when the parser is told" {
    var storage: [KeyParser.min_buffer]u8 = undefined;
    var parser: KeyParser = .init(&storage);
    parser.mouse_pixels = true;
    var events = parser.feed("\x1b[<0;400;120M");
    const m = events.next().?.mouse;
    try std.testing.expect(m.pixels);
    try std.testing.expectEqual(@as(u32, 400), m.x);
}

test "a sequence that is neither a key nor an answer comes back whole" {
    const cases = [_][]const u8{
        "\x1b]2;title\x07", // an OSC ended by BEL
        "\x1b(B", // a character set designation
        "\x1b[2M", // delete lines, which no terminal sends as input
    };
    for (cases) |bytes| try expectUnhandled(bytes);
}

test "an rxvt mouse report is framed whole, and the key behind it survives" {
    var storage: [KeyParser.min_buffer]u8 = undefined;
    var parser: KeyParser = .init(&storage);

    // Every byte of it is a parameter or a final, so the framing needs
    // nothing the sequence does not already say -- unlike the X10 form, whose
    // three fields are counted rather than read.
    var events = parser.feed("\x1b[32;72;44Ma");
    try std.testing.expectEqual(@as(u32, 40), events.next().?.mouse.x);
    try std.testing.expectEqual(Key{ .char = 'a' }, events.next().?.key.key);
    try std.testing.expectEqual(@as(?Event, null), events.next());
}

test "an XTGETTCAP reply is framed whole, and the key behind it survives" {
    var storage: [KeyParser.min_buffer]u8 = undefined;
    var parser: KeyParser = .init(&storage);

    // The payload is hex precisely so that a capability whose value is an
    // escape sequence cannot end the reply carrying it. The framing has to
    // hold for the whole of it, or the bytes after it arrive as keypresses.
    var events = parser.feed("\x1bP1+r6b656e64=1b4f46\x1b\\a");
    const reply = events.next().?.reply.capability;
    try std.testing.expect(reply.known);
    try std.testing.expectEqual(Key{ .char = 'a' }, events.next().?.key.key);
    try std.testing.expectEqual(@as(?Event, null), events.next());
}

test "the bytes of a sequence already searched for its end are not searched again" {
    // A byte that would end each sequence, or its run, planted behind where
    // the parser has got to: it is seen only by one that starts over.
    const cases = [_]struct { head: []const u8, fill: u8, end: u8, tail: []const u8 }{
        .{ .head = "\x1b]", .fill = 'x', .end = seq.bel, .tail = "\x07" },
        .{ .head = "\x1b[?", .fill = '1', .end = 'h', .tail = "u" },
        .{ .head = "\x1bO", .fill = '1', .end = 'P', .tail = "A" },
        .{ .head = "\x1b(", .fill = '(', .end = 'B', .tail = "B" },
        .{ .head = "\x1b[ ", .fill = ' ', .end = 'q', .tail = "q" },
        .{ .head = "\x1b[ 1", .fill = '1', .end = 'q', .tail = "q" },
    };
    for (cases) |case| {
        var storage: [KeyParser.min_buffer]u8 = undefined;
        var parser: KeyParser = .init(&storage);
        var first = parser.feed(case.head);
        try std.testing.expectEqual(@as(?Event, null), first.next());
        for (0..32) |_| {
            var events = parser.feed(&.{case.fill});
            try std.testing.expectEqual(@as(?Event, null), events.next());
        }
        storage[8] = case.end;
        var last = parser.feed(case.tail);
        try std.testing.expectEqual(case.head.len + 32 + case.tail.len, last.next().?.unhandled.len);
        try std.testing.expectEqual(@as(?Event, null), last.next());
    }
}

test "an XTGETTCAP reply cut in half is held until the rest of it arrives" {
    var storage: [KeyParser.min_buffer]u8 = undefined;
    var parser: KeyParser = .init(&storage);

    var held = parser.feed("\x1bP1+r436f=32");
    try std.testing.expectEqual(@as(?Event, null), held.next());
    try std.testing.expectEqual(@as(usize, 12), parser.pending().len);

    var events = parser.feed("3536\x1b\\");
    try std.testing.expect(events.next().?.reply.capability.known);
    try std.testing.expectEqual(@as(?Event, null), events.next());
}

test "a mouse report and the key after it both come out, and so does an unread sequence" {
    var storage: [KeyParser.min_buffer]u8 = undefined;
    var parser: KeyParser = .init(&storage);
    var events = parser.feed("\x1b[<0;40;12Ma\x1b]2;t\x07b");
    try std.testing.expectEqual(@as(u32, 40), events.next().?.mouse.x);
    try std.testing.expectEqual(Key{ .char = 'a' }, events.next().?.key.key);
    try std.testing.expectEqualStrings("\x1b]2;t\x07", events.next().?.unhandled);
    try std.testing.expectEqual(Key{ .char = 'b' }, events.next().?.key.key);
    try std.testing.expectEqual(@as(?Event, null), events.next());
}

test "a mouse report and the key after it both come out" {
    var storage: [KeyParser.min_buffer]u8 = undefined;
    var parser: KeyParser = .init(&storage);
    var events = parser.feed("\x1b[<0;40;12Ma");
    try std.testing.expectEqual(@as(u32, 12), events.next().?.mouse.y);
    try std.testing.expectEqual(Key{ .char = 'a' }, events.next().?.key.key);
    try std.testing.expectEqual(@as(?Event, null), events.next());
}

test "a control string a terminal abandoned does not eat what follows" {
    var storage: [KeyParser.min_buffer]u8 = undefined;
    var parser: KeyParser = .init(&storage);
    var events = parser.feed("\x1b]52;c;aGk=\x1b[A");
    try std.testing.expectEqualStrings("\x1b]52;c;aGk=", events.next().?.unhandled);
    try std.testing.expectEqual(Key.up, events.next().?.key.key);
    try std.testing.expectEqual(@as(?Event, null), events.next());
}

test "a sequence with a parameter byte behind an intermediate is one event, through its last byte" {
    try expectUnhandled("\x1b[ 1m");
    try expectUnhandled("\x1b[?997 ;1n");
    try expectUnhandled("\x1b[2 1$y");
    try expectUnhandled("\x1b[1 5A");

    // The same a byte at a time, with nothing of it read as typed.
    const bytes = "\x1b[1 5A";
    var storage: [KeyParser.min_buffer]u8 = undefined;
    var parser: KeyParser = .init(&storage);
    for (bytes[0 .. bytes.len - 1]) |b| {
        var events = parser.feed(&.{b});
        try std.testing.expectEqual(@as(?Event, null), events.next());
    }
    var last = parser.feed("A");
    try std.testing.expectEqualStrings(bytes, last.next().?.unhandled);
}

test "a sequence a control or the next one abandons comes back framed, not as text" {
    const cases = [_]struct { cut: []const u8, next: []const u8, key: Key }{
        .{ .cut = "\x1b[<0;40;1", .next = "\x1b[A", .key = .up },
        .{ .cut = "\x1b[1;5", .next = "\r", .key = .enter },
        .{ .cut = "\x1b[4 ", .next = "\r", .key = .enter },
        .{ .cut = "\x1b[4 7", .next = "\x1b[A", .key = .up },
        .{ .cut = "\x1b[?25", .next = "\u{e9}", .key = .{ .char = 0xe9 } },
        .{ .cut = "\x1b[[", .next = "\x1b[A", .key = .up },
        .{ .cut = "\x1bO5", .next = "\x1b[A", .key = .up },
        .{ .cut = "\x1b((", .next = "\r", .key = .enter },
    };
    for (cases) |case| {
        var storage: [KeyParser.min_buffer]u8 = undefined;
        var parser: KeyParser = .init(&storage);
        var input: [16]u8 = undefined;
        @memcpy(input[0..case.cut.len], case.cut);
        @memcpy(input[case.cut.len..][0..case.next.len], case.next);
        var events = parser.feed(input[0 .. case.cut.len + case.next.len]);
        try std.testing.expectEqualStrings(case.cut, events.next().?.unhandled);
        try std.testing.expectEqual(case.key, events.next().?.key.key);
        try std.testing.expectEqual(@as(?Event, null), events.next());
    }
}

test "an over-long sequence ends in front of the byte that abandons it" {
    for ([_][]const u8{ "\x1b[A", "\r", "\u{e9}" }, [_]Key{ .up, .enter, .{ .char = 0xe9 } }) |tail, key| {
        for ([_]usize{ KeyParser.min_buffer, KeyParser.min_buffer * 2 - 1 }) |len| {
            var input: [KeyParser.min_buffer * 2 + 3]u8 = @splat('1');
            input[0] = seq.esc;
            input[1] = '[';
            @memcpy(input[len..][0..tail.len], tail);

            var storage: [KeyParser.min_buffer]u8 = undefined;
            var parser: KeyParser = .init(&storage);
            var events = parser.feed(input[0 .. len + tail.len]);
            try std.testing.expectEqual(len, events.next().?.overflow);
            try std.testing.expectEqual(key, events.next().?.key.key);
            try std.testing.expectEqual(@as(?Event, null), events.next());
        }
    }
}

// But for one of rxvt's: what is skipped is not known for the number of a key,
// so a `$` behind it does not end it.
test "a sequence too long for the buffer ends where one that fits does" {
    const Shape = struct { head: []const u8, fill: u8, tail: []const u8 };
    const shapes = [_]Shape{
        .{ .head = "\x1b[", .fill = '1', .tail = "mA" },
        .{ .head = "\x1b[ ", .fill = '1', .tail = " 1qA" },
        .{ .head = "\x1b[", .fill = '1', .tail = "\x7fA" },
        .{ .head = "\x1bO", .fill = '1', .tail = "PA" },
        .{ .head = "\x1bO", .fill = '1', .tail = " A" },
        .{ .head = "\x1bO", .fill = '1', .tail = "/A" },
        .{ .head = "\x1b", .fill = ' ', .tail = "0A" },
        .{ .head = "\x1b", .fill = '(', .tail = "?A" },
        .{ .head = "\x1b(", .fill = ' ', .tail = "BA" },
        .{ .head = "\x1b(", .fill = ' ', .tail = "\rA" },
        .{ .head = "\x1b]", .fill = 'x', .tail = "\x1b\\A" },
        .{ .head = "\x1b]", .fill = 'x', .tail = "\x07A" },
        .{ .head = "\x1bP", .fill = 'x', .tail = "\x18A" },
    };
    for (shapes) |shape| {
        // The buffer ends at each place near the end of the sequence.
        for (KeyParser.min_buffer - 3..KeyParser.min_buffer + 4) |body| {
            var input: [KeyParser.min_buffer + 16]u8 = @splat(shape.fill);
            @memcpy(input[0..shape.head.len], shape.head);
            @memcpy(input[body..][0..shape.tail.len], shape.tail);
            const bytes = input[0 .. body + shape.tail.len];

            var small_storage: [KeyParser.min_buffer]u8 = undefined;
            var small: KeyParser = .init(&small_storage);
            var small_events = small.feed(bytes);
            var large_storage: [KeyParser.min_buffer * 2]u8 = undefined;
            var large: KeyParser = .init(&large_storage);
            var large_events = large.feed(bytes);

            const whole = large_events.next().?.unhandled;
            switch (small_events.next().?) {
                .overflow => |n| try std.testing.expectEqual(whole.len, n),
                .unhandled => |framed| try std.testing.expectEqualStrings(whole, framed),
                else => return error.TestUnexpectedResult,
            }
            // What follows is the same, wherever a run of text was cut.
            var want_buffer: [1024]u8 = undefined;
            var want: std.Io.Writer = .fixed(&want_buffer);
            while (large_events.next()) |event| try transcribeEvent(event, &want);
            var got_buffer: [1024]u8 = undefined;
            var got: std.Io.Writer = .fixed(&got_buffer);
            while (small_events.next()) |event| try transcribeEvent(event, &got);
            try std.testing.expect(want.buffered().len != 0);
            try std.testing.expectEqualStrings(want.buffered(), got.buffered());
        }
    }
}

test "a control string cancelled by CAN or SUB does not eat what follows" {
    for ([_]struct { byte: u8, key: u21 }{ .{ .byte = 0x18, .key = 'x' }, .{ .byte = 0x1a, .key = 'z' } }) |cancel| {
        // One that fits the buffer, and one too long for it.
        for ([_]usize{ 10, KeyParser.min_buffer * 2 }) |len| {
            var input: [KeyParser.min_buffer * 2 + 2]u8 = @splat('x');
            input[0] = seq.esc;
            input[1] = ']';
            input[len] = cancel.byte;
            input[len + 1] = 'a';

            var storage: [KeyParser.min_buffer]u8 = undefined;
            var parser: KeyParser = .init(&storage);
            var events = parser.feed(input[0 .. len + 2]);
            switch (events.next().?) {
                .unhandled => |bytes| try std.testing.expectEqualStrings(input[0..len], bytes),
                .overflow => |n| try std.testing.expectEqual(len, n),
                else => return error.TestUnexpectedResult,
            }
            const held = events.next().?.key;
            try std.testing.expectEqual(Key{ .char = cancel.key }, held.key);
            try std.testing.expect(held.mods.ctrl);
            try std.testing.expectEqual(Key{ .char = 'a' }, events.next().?.key.key);
            try std.testing.expectEqual(@as(?Event, null), events.next());
        }
    }
}

test "a sequence split across feeds is one event when it is whole" {
    var storage: [KeyParser.min_buffer]u8 = undefined;
    var parser: KeyParser = .init(&storage);

    // Byte by byte, which is what a terminal on a slow link looks like.
    const whole = "\x1b[97:65:97;2:3;65u";
    for (whole[0 .. whole.len - 1]) |byte| {
        var events = parser.feed(&[_]u8{byte});
        try std.testing.expectEqual(@as(?Event, null), events.next());
        try std.testing.expect(parser.pending().len != 0);
    }

    var events = parser.feed(whole[whole.len - 1 ..]);
    const ev = events.next().?.key;
    try std.testing.expectEqual(Key{ .char = 'a' }, ev.key);
    try std.testing.expectEqual(@as(?u21, 'A'), ev.shifted);
    try std.testing.expectEqual(Kind.release, ev.kind);
    try std.testing.expectEqual(@as(?Event, null), events.next());
    try std.testing.expectEqual(@as(usize, 0), parser.pending().len);
}

test "a multi-byte codepoint split across feeds is one key" {
    var storage: [KeyParser.min_buffer]u8 = undefined;
    var parser: KeyParser = .init(&storage);

    var first = parser.feed("\xf0\x9f");
    try std.testing.expectEqual(@as(?Event, null), first.next());
    var second = parser.feed("\x99\x82");
    try std.testing.expectEqual(Key{ .char = 0x1f642 }, second.next().?.key.key);
    try std.testing.expectEqual(@as(?Event, null), second.next());
}

test "a sequence lying across the end of the buffer is completed, not dropped" {
    // The buffer fills, its tail is half a sequence, and the rest of that
    // sequence is still in the bytes the caller handed over. Topping up on
    // `.incomplete` is what finishes it; without that the half that fitted
    // is dropped and the half that follows decodes as whatever it looks
    // like on its own.
    const cycle = "\x1b[48;24;80;384;640t" ++ "abcdefg";
    const rounds = 40;
    var input: [cycle.len * rounds]u8 = undefined;
    for (0..rounds) |i| @memcpy(input[i * cycle.len ..][0..cycle.len], cycle);

    for ([_]usize{ 1, 7, 64, 129, input.len }) |read| {
        var storage: [KeyParser.min_buffer]u8 = undefined;
        var parser: KeyParser = .init(&storage);

        var sizes: usize = 0;
        var offset: usize = 0;
        while (offset < input.len) {
            const end = @min(offset + read, input.len);
            var events = parser.feed(input[offset..end]);
            while (events.next()) |event| {
                if (event == .resize) {
                    sizes += 1;
                    try std.testing.expectEqual(@as(u32, 24), event.resize.rows);
                }
            }
            offset = end;
        }
        try std.testing.expectEqual(@as(usize, rounds), sizes);
        try std.testing.expectEqual(@as(usize, 0), parser.pending().len);
    }
}

test "a feed longer than the buffer drains through it" {
    var storage: [KeyParser.min_buffer]u8 = undefined;
    var parser: KeyParser = .init(&storage);

    // Cut into runs wherever the buffer ends, and every byte accounted for.
    var input: [1000]u8 = @splat('x');
    var events = parser.feed(&input);
    var seen: usize = 0;
    while (events.next()) |event| {
        for (event.text) |b| try std.testing.expectEqual(@as(u8, 'x'), b);
        seen += event.text.len;
    }
    try std.testing.expectEqual(@as(usize, input.len), seen);
    try std.testing.expectEqual(@as(usize, 0), parser.pending().len);
}

test "an abandoned iterator exposes the unread tail for a later feed" {
    var storage: [KeyParser.min_buffer]u8 = undefined;
    var parser: KeyParser = .init(&storage);

    const input = corpus.repeat("a", KeyParser.min_buffer) ++ "b";
    var first = parser.feed(input);
    const run = first.next().?.text;
    try std.testing.expectEqual(@as(usize, KeyParser.min_buffer), run.len);

    const unread = first.remainder();
    try std.testing.expectEqualStrings("b", unread);

    var resumed = parser.feed(unread);
    try std.testing.expectEqual(Key{ .char = 'b' }, resumed.next().?.key.key);
    try std.testing.expectEqual(@as(?Event, null), resumed.next());
}

test "single-byte ASCII keys need no retained storage and own their text" {
    var storage: [KeyParser.min_buffer]u8 = @splat(0xa5);
    var parser = KeyParser.init(&storage);
    for (0..128) |value| {
        if (value == seq.esc) continue;
        var input = [_]u8{@intCast(value)};
        var events = parser.feed(&input);
        const event = events.next().?;
        try std.testing.expect(event == .key);
        const saved = event.key;
        input[0] = '?';
        // The value outlives the input; the caller's retained buffer was not
        // used as a temporary for a byte that was already a complete key.
        try std.testing.expectEqual(saved, event.key);
        try std.testing.expectEqualSlices(u8, &@as([KeyParser.min_buffer]u8, @splat(0xa5)), &storage);
        try std.testing.expectEqual(@as(usize, 0), events.remainder().len);
        try std.testing.expectEqual(@as(?Event, null), events.next());
        try std.testing.expectEqual(@as(usize, 0), parser.pending().len);
    }
}

test "a split plain CSI final needs no retained storage" {
    const cases = [_]struct { final: u8, event: Event }{
        .{ .final = 'A', .event = .{ .key = .{ .key = .up } } },
        .{ .final = 'D', .event = .{ .key = .{ .key = .left } } },
        .{ .final = 'Z', .event = .{ .key = .{ .key = .tab, .mods = .{ .shift = true } } } },
        .{ .final = 'I', .event = .focus_in },
        .{ .final = 'O', .event = .focus_out },
    };
    for (cases) |case| {
        var storage: [KeyParser.min_buffer]u8 = @splat(0xa5);
        var parser = KeyParser.init(&storage);
        var prefix = parser.feed("\x1b[");
        try std.testing.expectEqual(@as(?Event, null), prefix.next());
        const before = storage;
        var events = parser.feed(&.{case.final});
        try std.testing.expectEqualDeep(case.event, events.next().?);
        try std.testing.expectEqualSlices(u8, &before, &storage);
        try std.testing.expectEqual(@as(?Event, null), events.next());
        try std.testing.expectEqual(@as(usize, 0), parser.pending().len);
    }
}

test "a held prefix survives empty feeds and an iterator stopped after its key" {
    var storage: [KeyParser.min_buffer]u8 = undefined;
    var parser = KeyParser.init(&storage);
    var first = parser.feed("\x1b[");
    try std.testing.expectEqual(@as(?Event, null), first.next());
    for (0..3) |_| {
        var empty = parser.feed("");
        try std.testing.expectEqual(@as(?Event, null), empty.next());
        try std.testing.expectEqualStrings("\x1b[", parser.pending());
    }
    var second = parser.feed("Ab");
    try std.testing.expectEqual(Key.up, second.next().?.key.key);
    var resumed = parser.feed(second.remainder());
    try std.testing.expectEqual(Key{ .char = 'b' }, resumed.next().?.key.key);
    try std.testing.expectEqual(@as(?Event, null), resumed.next());
}

test "a lone escape is held, never guessed at" {
    var storage: [KeyParser.min_buffer]u8 = undefined;
    var parser: KeyParser = .init(&storage);

    var events = parser.feed("\x1b");
    try std.testing.expectEqual(@as(?Event, null), events.next());
    try std.testing.expectEqualStrings("\x1b", parser.pending());

    // The caller's timeout expired, so the caller decides.
    try std.testing.expectEqual(Key.escape, parser.flush().?.key.key);
    try std.testing.expectEqual(@as(usize, 0), parser.pending().len);
    try std.testing.expectEqual(@as(?Event, null), parser.flush());
}

test "flush resolves every two-byte introducer, each of which is alt and a key too" {
    var storage: [KeyParser.min_buffer]u8 = undefined;
    for (" !\"#$%&'()*+,-./[O]PX^_") |introducer| {
        var parser: KeyParser = .init(&storage);
        var events = parser.feed(&.{ seq.esc, introducer });
        try std.testing.expectEqual(@as(?Event, null), events.next());
        try std.testing.expect(parser.undecided());
        const ev = parser.flush().?.key;
        try std.testing.expectEqual(Key{ .char = introducer }, ev.key);
        try std.testing.expectEqual(Modifiers{ .alt = true }, ev.mods);
        try std.testing.expectEqual(@as(usize, 0), parser.pending().len);
    }
}

test "undecided is true exactly when flush would settle a key" {
    var storage: [KeyParser.min_buffer]u8 = undefined;
    const inputs = [_][]const u8{
        "",       "\x1b",          "\x1b[",    "\x1bO",    "\x1b[1", "\x1b[1;5", "\x1b]0;t",
        "a",      "\x1bP",         "\x1b\x1b", "\x1b[A",   "\x1bOA", "x\x1b",    "\x1b[<0;1",
        "\x1b[?", "\x1b]8;;u\x1b", "\xe2\x82", "\x1b\xe2", "\x1b_G",
    };
    for (inputs) |input| {
        var parser: KeyParser = .init(&storage);
        var events = parser.feed(input);
        while (events.next()) |_| {}
        const undecided = parser.undecided();
        const settled = parser.flush();
        const key = if (settled) |event| event == .key else false;
        std.testing.expectEqual(key, undecided) catch |err| {
            std.log.err("pending {f}\n", .{std.ascii.hexEscape(input, .lower)});
            return err;
        };
    }

    // The tail of an over-long sequence is not a key, though it ends on one
    // of the bytes that would be.
    var parser: KeyParser = .init(&storage);
    var long: [KeyParser.min_buffer + 8]u8 = undefined;
    long[0] = 0x1b;
    long[1] = ']';
    @memset(long[2..], 'x');
    var events = parser.feed(&long);
    while (events.next()) |_| {}
    var tail = parser.feed("\x1b");
    while (tail.next()) |_| {}
    try std.testing.expect(!parser.undecided());
    try std.testing.expect(parser.flush().? == .overflow);
}

test "flush throws away a sequence the terminal began and did not finish" {
    var storage: [KeyParser.min_buffer]u8 = undefined;
    var parser: KeyParser = .init(&storage);

    var events = parser.feed("\x1b[1;5");
    try std.testing.expectEqual(@as(?Event, null), events.next());
    try std.testing.expectEqual(@as(?Event, null), parser.flush());
    try std.testing.expectEqual(@as(usize, 0), parser.pending().len);
}

test "reset forgets a half-arrived sequence" {
    var storage: [KeyParser.min_buffer]u8 = undefined;
    var parser: KeyParser = .init(&storage);

    var events = parser.feed("\x1b[1;");
    try std.testing.expectEqual(@as(?Event, null), events.next());
    parser.reset();
    try std.testing.expectEqual(@as(usize, 0), parser.pending().len);

    var again = parser.feed("a");
    try std.testing.expectEqual(Key{ .char = 'a' }, again.next().?.key.key);
}

test "a sequence longer than the buffer is reported, and the stream resumes at its end" {
    var storage: [KeyParser.min_buffer]u8 = undefined;
    var parser: KeyParser = .init(&storage);

    // A CSI whose parameters do not fit anywhere, and its final byte well
    // past the end of the buffer.
    var long: [KeyParser.min_buffer * 3]u8 = @splat('1');
    long[0] = seq.esc;
    long[1] = '[';
    long[long.len - 1] = 'm';

    var events = parser.feed(&long);
    try std.testing.expectEqual(@as(usize, long.len), events.next().?.overflow);
    try std.testing.expectEqual(@as(?Event, null), events.next());
    try std.testing.expectEqual(@as(usize, 0), parser.pending().len);

    var after = parser.feed("a");
    try std.testing.expectEqual(Key{ .char = 'a' }, after.next().?.key.key);
}

test "an overflowing control string keeps the escape at the buffer boundary" {
    for ([_]u8{ ']', 'P', 'X', '^', '_' }) |introducer| {
        for ([_][]const u8{ "\\\x1b[A", "[A" }) |ending| {
            const full = KeyParser.min_buffer;
            var input: [full + 4]u8 = undefined;
            input[0] = seq.esc;
            input[1] = introducer;
            @memset(input[2 .. full - 1], 'x');
            input[full - 1] = seq.esc;
            @memcpy(input[full..][0..ending.len], ending);
            for ([_]bool{ false, true }) |split| {
                var buffer: [full]u8 = undefined;
                var parser = KeyParser.init(&buffer);
                var events = parser.feed(input[0..if (split) full else full + ending.len]);
                if (split) {
                    try std.testing.expect(events.next() == null);
                    events = parser.feed(input[full..][0..ending.len]);
                }
                const overflow = events.next();
                try std.testing.expect(overflow != null);
                try std.testing.expectEqual(@as(usize, if (ending[0] == '\\') full + 1 else full - 1), overflow.?.overflow);
                try std.testing.expectEqualDeep(Event{ .key = .{ .key = .up } }, events.next().?);
                try std.testing.expect(events.next() == null);
                try std.testing.expectEqual(@as(usize, 0), parser.pending().len);
            }
        }
    }
}

test "flushing an overflowing string counts its undecided escape" {
    var buffer: [KeyParser.min_buffer]u8 = undefined;
    var parser = KeyParser.init(&buffer);
    var first = parser.feed("\x1b]" ++ corpus.repeat("x", KeyParser.min_buffer - 2));
    try std.testing.expect(first.next() == null);
    var tail = parser.feed("x\x1b");
    try std.testing.expect(tail.next() == null);
    try std.testing.expectEqual(@as(usize, KeyParser.min_buffer + 2), parser.flush().?.overflow);
    try std.testing.expectEqual(@as(usize, 0), parser.pending().len);
}

test "an over-long reply is one overflow, not three hundred keypresses" {
    // The case this exists for. An OSC 52 reply is as long as whatever was
    // copied, and its payload is base64 -- so a parser that cleared its
    // buffer and started again in the middle of one handed the caller a few
    // hundred keys the user never typed.
    const head = seq.osc ++ "52;c;";
    const tail = seq.st;
    var reply: [412]u8 = @splat('A');
    @memcpy(reply[0..head.len], head);
    @memcpy(reply[reply.len - tail.len ..], tail);

    for ([_]usize{ 1, 13, 64, 200, reply.len }) |read| {
        var storage: [KeyParser.min_buffer]u8 = undefined;
        var parser: KeyParser = .init(&storage);

        var overflows: usize = 0;
        var others: usize = 0;
        var offset: usize = 0;
        while (offset < reply.len) {
            const end = @min(offset + read, reply.len);
            var events = parser.feed(reply[offset..end]);
            while (events.next()) |event| switch (event) {
                .overflow => |n| {
                    overflows += 1;
                    try std.testing.expectEqual(@as(usize, reply.len), n);
                },
                else => others += 1,
            };
            offset = end;
        }
        try std.testing.expectEqual(@as(usize, 1), overflows);
        try std.testing.expectEqual(@as(usize, 0), others);

        // And the key behind it is the next thing out.
        var after = parser.feed("a");
        try std.testing.expectEqual(Key{ .char = 'a' }, after.next().?.key.key);
    }
}

test "a reply that fits needs no overflow at all" {
    // The same reply against a buffer sized for it: one sequence, whole.
    const head = seq.osc ++ "52;c;";
    var reply: [412]u8 = @splat('A');
    @memcpy(reply[0..head.len], head);
    @memcpy(reply[reply.len - seq.st.len ..], seq.st);

    var storage: [1024]u8 = undefined;
    var parser: KeyParser = .init(&storage);
    var events = parser.feed(&reply);
    try std.testing.expectEqualStrings(&reply, events.next().?.unhandled);
    try std.testing.expectEqual(@as(?Event, null), events.next());
}

test "an over-long sequence whose end never arrives is reported by flush" {
    var storage: [KeyParser.min_buffer]u8 = undefined;
    var parser: KeyParser = .init(&storage);

    var long: [KeyParser.min_buffer * 2]u8 = @splat('x');
    long[0] = seq.esc;
    long[1] = ']';

    var events = parser.feed(&long);
    try std.testing.expectEqual(@as(?Event, null), events.next());
    try std.testing.expectEqual(@as(usize, long.len), parser.flush().?.overflow);
    try std.testing.expectEqual(@as(?Event, null), parser.flush());
}

test "an over-long control string ends at the ESC that starts the next one" {
    // An abandoned string does not swallow what follows it, whether or not
    // it fitted in the buffer.
    var storage: [KeyParser.min_buffer]u8 = undefined;
    var parser: KeyParser = .init(&storage);

    var input: [KeyParser.min_buffer * 2 + 3]u8 = @splat('x');
    input[0] = seq.esc;
    input[1] = ']';
    input[input.len - 3] = seq.esc;
    input[input.len - 2] = '[';
    input[input.len - 1] = 'A';

    var events = parser.feed(&input);
    try std.testing.expectEqual(@as(usize, input.len - 3), events.next().?.overflow);
    try std.testing.expectEqual(Key.up, events.next().?.key.key);
    try std.testing.expectEqual(@as(?Event, null), events.next());
}

test "reset forgets a sequence that was being skipped past" {
    var storage: [KeyParser.min_buffer]u8 = undefined;
    var parser: KeyParser = .init(&storage);

    var long: [KeyParser.min_buffer * 2]u8 = @splat('x');
    long[0] = seq.esc;
    long[1] = ']';

    var events = parser.feed(&long);
    try std.testing.expectEqual(@as(?Event, null), events.next());
    parser.reset();
    try std.testing.expectEqual(@as(?Event, null), parser.flush());

    var again = parser.feed("a");
    try std.testing.expectEqual(Key{ .char = 'a' }, again.next().?.key.key);
}

test "a malformed UTF-8 byte is dropped rather than becoming a key" {
    var buffer: [8]Event = undefined;

    // A continuation byte with nothing in front of it.
    const stray = collect("\x80a", &buffer);
    try std.testing.expectEqual(@as(usize, 1), stray.len);
    try std.testing.expectEqual(Key{ .char = 'a' }, stray[0].key.key);

    // A lead byte followed by something that is not a continuation.
    const broken = collect("\xc3(", &buffer);
    try std.testing.expectEqual(@as(usize, 1), broken.len);
    try std.testing.expectEqual(Key{ .char = '(' }, broken[0].key.key);
}

test "a lead byte holds back nothing that cannot finish its codepoint" {
    for ([_][]const u8{ "\xe9q", "\xf0\x9fq", "\x1b\xe9q" }) |bytes| {
        const ev = oneKey(bytes).?;
        try std.testing.expectEqual(Key{ .char = 'q' }, ev.key);
    }
    // Bytes no codepoint begins with are dropped with nothing behind them.
    for ([_][]const u8{ "\xc0", "\xf5", "\xe0\x9b", "\xed\xa0", "\xf0\x8f", "\xf4\x90" }) |bytes| {
        var none: [KeyParser.min_buffer]u8 = undefined;
        var dropping: KeyParser = .init(&none);
        var dropped = dropping.feed(bytes);
        try std.testing.expectEqual(@as(?Event, null), dropped.next());
        try std.testing.expectEqual(@as(usize, 0), dropping.pending().len);
    }

    // An Escape behind one is a lone Escape.
    var storage: [KeyParser.min_buffer]u8 = undefined;
    var parser: KeyParser = .init(&storage);
    var events = parser.feed("\xe9\x1b");
    try std.testing.expectEqual(@as(?Event, null), events.next());
    try std.testing.expect(parser.undecided());
    try std.testing.expectEqual(Key.escape, parser.flush().?.key.key);

    // One that can still be finished is held.
    var held = parser.feed("\xf0\x9f\x99");
    try std.testing.expectEqual(@as(?Event, null), held.next());
    try std.testing.expectEqual(@as(usize, 3), parser.pending().len);
}

test "a sequence this parser cannot hold parameters for still comes back whole" {
    // Nine parameters, one more than the parser keeps.
    try expectUnhandled("\x1b[1;2;3;4;5;6;7;8;9A");
    // A number too large for the field it would be read into.
    try expectUnhandled("\x1b[99999999999u");
    // A codepoint past the end of Unicode.
    try expectUnhandled("\x1b[1114112u");
    // An event type the protocol does not define.
    try expectUnhandled("\x1b[97;1:9u");
}

test "modifiers survive a round trip through their bits" {
    for (0..256) |value| {
        const bits: u8 = @intCast(value);
        try std.testing.expectEqual(bits, Modifiers.fromBits(bits).bits());
    }
    try std.testing.expect(!(Modifiers{}).any());
    try std.testing.expect((Modifiers{ .shift = true }).any());
}

test "a key event is a value, so two of the same compare equal" {
    const a = oneKey("\x1b[97;;97u").?;
    const b = oneKey("\x1b[97;;97u").?;
    try std.testing.expectEqual(a, b);
}

/// Feeds `bytes` to a fresh parser in the pieces `cuts` marks, checks what
/// holds of every event, and writes the events to `out` in a form that does
/// not depend on where the pieces were cut.
///
/// Where a read ends decides whether printable text arrives as one run or
/// as keys and shorter runs, and nothing else; so text runs and the plain
/// keys that carry text are written as the text they carry, and every other
/// event as itself.
fn transcribe(bytes: []const u8, cuts: []const usize, out: *std.Io.Writer) !void {
    var storage: [KeyParser.min_buffer]u8 = undefined;
    var parser: KeyParser = .init(&storage);

    var from: usize = 0;
    for (0..cuts.len + 1) |piece| {
        const to = if (piece == cuts.len) bytes.len else cuts[piece];
        var events = parser.feed(bytes[from..to]);
        from = to;
        while (events.next()) |event| {
            try checkEvent(event, &storage);
            try transcribeEvent(event, out);
        }
        try std.testing.expect(parser.pending().len < storage.len);
    }

    // Whatever is left resolves, and the parser is empty afterwards.
    if (parser.flush()) |event| try transcribeEvent(event, out);
    try std.testing.expectEqual(@as(usize, 0), parser.pending().len);
}

/// What holds of every event: keys carry valid text and codepoints, and
/// every borrowed slice is whole, non-empty and inside the parser's buffer.
fn checkEvent(event: Event, storage: []const u8) !void {
    switch (event) {
        .key => |ev| {
            try std.testing.expect(ev.text_len <= KeyEvent.text_capacity);
            try std.testing.expect(std.unicode.utf8ValidateSlice(ev.text()));
            try strings.checkText(ev.text());
            if (ev.shifted) |cp| try std.testing.expect(cp <= 0x10ffff);
            if (ev.base) |cp| try std.testing.expect(cp <= 0x10ffff);
        },
        .unhandled => |whole| {
            try std.testing.expect(whole.len != 0);
            try expectBorrowed(whole, storage);
        },
        .text => |run| {
            // Valid UTF-8 of more than one codepoint -- one is a key, not a
            // run -- and none of them a control.
            try std.testing.expect(run.len >= 2);
            try std.testing.expect(std.unicode.utf8ValidateSlice(run));
            try strings.checkText(run);
            try expectBorrowed(run, storage);
        },
        else => {},
    }
}

fn expectBorrowed(slice: []const u8, storage: []const u8) !void {
    try std.testing.expect(slice.len <= storage.len);
    try std.testing.expect(@intFromPtr(slice.ptr) >= @intFromPtr(storage.ptr)); // safe: addresses compared, never dereferenced
    try std.testing.expect(@intFromPtr(slice.ptr) + slice.len <= @intFromPtr(storage.ptr) + storage.len); // safe: addresses compared, never dereferenced
}

fn transcribeEvent(event: Event, out: *std.Io.Writer) !void {
    switch (event) {
        .text => |run| return out.writeAll(run),
        .key => |ev| if (ev.mods.bits() == 0 and ev.kind == .press and ev.text_len != 0 and
            ev.key == .char and ev.shifted == null and ev.base == null)
        {
            return out.writeAll(ev.text());
        },
        else => {},
    }
    try out.print("\x00{any}\x00", .{event});
}

test "fuzz KeyParser" {
    // The property: no input panics, no arithmetic overflows, every event
    // borrows only from the buffer it was given, the parser always makes
    // progress -- a feed that is run to null either empties the buffer or
    // leaves a partial sequence strictly shorter than the buffer -- and the
    // events do not depend on where the reads were cut.
    const fuzz = @import("shakedown");
    const examples = [_][]const u8{
        "\x1b[97:65:97;2:3;65u",
        "\x1b[27u",
        "\x1b[1;5A",
        "\x1b[[A",
        "\x1b[[B",
        "\x1b[[C",
        "\x1b[[D",
        "\x1b[[E",
        "\x1b[2$",
        "\x1b[5^",
        "\x1b[3@",
        "\x1b[a\x1bOa",
        "\x1b[3;2~",
        "\x1b[27;5;9~",
        "\x1b[200~pasted\x1b[201~",
        "\x1b[I\x1b[O",
        "\x1bOP\x1bOy",
        "\x1b[<0;40;12M",
        "\x1b]52;c;aGk=\x1b\\",
        "\x1b_Gi=31;OK\x1b\\",
        "\x1b\x1b[A",
        "\x1b",
        "\x1b[",
        "\xf0\x9f\x99\x82",
        "\x1b[1;2;3;4;5;6;7;8;9A",
        "\x1b[99999999999u",
        "hello world",
        "\x1b[200~a much longer pasted run\x1b[201~",
        "text\x01text\x7ftext",
        "\u{4e2d}\u{6587}\u{1f642}ab",
        "ab\u{9b}cd\x1b[97;;97:155u",
    };
    const property = struct {
        fn holds(bytes: []const u8, first: usize, second: usize) !void {
            // Every event is written out in full, and 256 bytes can be 256
            // events, so the transcript has no size to fix.
            var whole: std.Io.Writer.Allocating = .init(std.testing.allocator);
            defer whole.deinit();
            try transcribe(bytes, &.{}, &whole.writer);

            // Cut in two places a real read could have ended.
            const cuts = [2]usize{ @min(first, second), @max(first, second) };
            var split: std.Io.Writer.Allocating = .init(std.testing.allocator);
            defer split.deinit();
            try transcribe(bytes, &cuts, &split.writer);

            try std.testing.expectEqualStrings(whole.written(), split.written());
        }

        fn body(_: void, case: *fuzz.Case) !void {
            var input: [256]u8 = undefined;
            const bytes = fuzz.gen.mutated(case.source, &input, &examples);
            const first = fuzz.gen.intRange(case.source, usize, 0, bytes.len);
            const second = fuzz.gen.intRange(case.source, usize, 0, bytes.len);
            try holds(bytes, first, second);
        }
    };
    // Every example, cut at every pair of places.
    for (examples) |example| {
        for (0..example.len + 1) |first| {
            for (first..example.len + 1) |second| try property.holds(example, first, second);
        }
    }
    try fuzz.check(std.testing.allocator, {}, property.body, .{});
}

test "the events do not depend on where the reads were cut" {
    // Streams of the pieces the framing property builds from, cut at every
    // point.
    const fuzz = @import("shakedown");
    const property = struct {
        fn body(_: void, case: *fuzz.Case) !void {
            var picks: [24]u8 = undefined;
            var stream: [256]u8 = undefined;
            const bytes = buildStream(fuzz.gen.bytesInto(case.source, &picks), &stream);

            var whole: std.Io.Writer.Allocating = .init(case.gpa);
            try transcribe(bytes, &.{}, &whole.writer);
            var split: std.Io.Writer.Allocating = .init(case.gpa);
            for (0..bytes.len + 1) |cut| {
                split.clearRetainingCapacity();
                try transcribe(bytes, &.{cut}, &split.writer);
                try std.testing.expectEqualStrings(whole.written(), split.written());
            }
        }
    };
    try fuzz.check(std.testing.allocator, {}, property.body, .{ .cases = 1_000 });
}

test "fuzz the parameter scanner" {
    // The property: no parameter string panics or overflows, and what is read
    // back never claims more parameters than the parser holds.
    const fuzz = @import("shakedown");
    const examples = [_][]const u8{
        "",
        "1",
        "1;5",
        "97:65:97;2:3;65",
        ";5",
        "1;2;3;4;5;6;7;8;9",
        "1:2:3:4:5",
        "99999999999",
        "1;a",
    };
    const property = struct {
        fn holds(bytes: []const u8) !void {
            const params = scanParams(bytes) orelse return;
            try std.testing.expect(params.count <= max_params);
            for (0..params.count) |i| {
                try std.testing.expect(params.subs[i] <= max_subparams);
                for (0..max_subparams) |j| _ = params.get(i, j);
            }
        }

        fn body(_: void, case: *fuzz.Case) !void {
            var input: [64]u8 = undefined;
            try holds(fuzz.gen.mutated(case.source, &input, &examples));
        }
    };
    for (examples) |example| try property.holds(example);
    try fuzz.check(std.testing.allocator, {}, property.body, .{});
}

//=========================================================================
// A second framer, for the differential fuzz target.
//
// The parser above is recursive descent: it looks at a byte, calls the
// function that reads what that byte introduces, and that function decides
// where the sequence ends. What follows is the same grammar as a state
// machine -- a state per byte class, one pass, no calls -- written from the
// specifications rather than from the code above. Two implementations that
// do not share a line are two chances to be right, and a disagreement about
// where a sequence ends is a bug in one of them.
//
// It frames only what `ESC` introduces. Everything else in the stream is a
// codepoint or a control code, neither of which can contain an `ESC`, so the
// two framers cannot disagree about where the next sequence begins without
// disagreeing about one of these.
//=========================================================================

/// One escape-introduced sequence: where it began and how long it was.
const Frame = struct { start: usize, len: usize };

/// Every sequence `decode` frames out of `bytes`, in order.
fn frameWithParser(bytes: []const u8, out: []Frame) []Frame {
    var console: win32.State = .{};
    var frames: usize = 0;
    var i: usize = 0;
    while (i < bytes.len and frames < out.len) {
        const introduced = bytes[i] == seq.esc;
        const used = switch (decode(bytes[i..], 0, false, false, &console)) {
            .ready => |done| done.len,
            .skip => |n| n,
            .incomplete => break,
        };
        if (introduced) {
            out[frames] = .{ .start = i, .len = used };
            frames += 1;
        }
        i += used;
    }
    return out[0..frames];
}

/// The same, by the state machine below.
fn frameWithGrammar(bytes: []const u8, out: []Frame) []Frame {
    var frames: usize = 0;
    var i: usize = 0;
    while (i < bytes.len and frames < out.len) {
        if (bytes[i] != seq.esc) {
            // Neither framer can look past a codepoint the end of the bytes
            // cuts: what follows might complete it, so a streaming framer
            // waits there and frames nothing after it. A byte no codepoint
            // starts with, or one the next byte does not go on with, stands
            // alone: nothing completes it.
            if (cutCodepoint(bytes[i..])) break;
            i += 1;
            continue;
        }
        const used = frameEscape(bytes[i..]) orelse break;
        out[frames] = .{ .start = i, .len = used };
        frames += 1;
        i += used;
    }
    return out[0..frames];
}

/// Whether `bytes` is the start of a codepoint and holds too few bytes of it.
fn cutCodepoint(bytes: []const u8) bool {
    const n = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return false;
    if (n <= bytes.len) return false;
    // Finished with each byte the lead bytes that narrow the second one allow.
    for ([_]u8{ 0x80, 0x90, 0xa0 }) |fill| {
        var whole: [4]u8 = @splat(fill);
        @memcpy(whole[0..bytes.len], bytes);
        if (std.unicode.utf8ValidateSlice(whole[0..n])) return true;
    }
    return false;
}

/// Where the sequence beginning at `bytes[0]`, which is an `ESC`, ends, or
/// null when the bytes do not hold the whole of it.
///
/// A length of one is an `ESC` before a second `ESC`, which introduces
/// nothing. A sequence with a byte in it the grammar does not allow there
/// ends in front of that byte, and the machine starts again at it.
fn frameEscape(bytes: []const u8) ?usize {
    aegis.assert.invariant(bytes.len != 0, "bytes.len != 0");
    aegis.assert.invariant(bytes[0] == seq.esc, "bytes[0] == seq.esc");
    if (bytes.len == 1) return null;
    const b = bytes[1];
    if (b == seq.esc) return 1;
    return switch (b) {
        '[' => frameCsi(bytes),
        'O' => frameSs3(bytes),
        ']', 'P', 'X', '^', '_' => frameString(bytes),
        0x20...0x2f => frameShortEscape(bytes),
        else => frameAlt(bytes),
    };
}

/// Alt introduces one ASCII key or one complete UTF-8 codepoint.
fn frameAlt(bytes: []const u8) ?usize {
    const b = bytes[1];
    if (b < 0x80) return 2;
    const n = std.unicode.utf8ByteSequenceLength(b) catch return 2;
    if (cutCodepoint(bytes[1..])) return null;
    if (1 + n > bytes.len) return 2;
    _ = utf8.decode(bytes[1..][0..n]) catch return 2;
    return 1 + n;
}

/// CSI parameters precede intermediate bytes, followed by one final byte.
fn frameCsi(bytes: []const u8) ?usize {
    var i: usize = 2;
    if (i == bytes.len) return null;
    if (bytes[i] == '[') {
        i += 1;
        if (i == bytes.len) return null;
        return if (bytes[i] >= 0x40 and bytes[i] <= 0x7e) i + 1 else i;
    }
    const marked = bytes[i] >= '<' and bytes[i] <= '?';
    if (marked) i += 1;
    const parameter_start = i;
    while (i < bytes.len and bytes[i] >= 0x30 and bytes[i] <= 0x3f) : (i += 1) {}
    const parameterised = i != parameter_start;
    if (i < bytes.len and bytes[i] == '$' and !marked and rxvtShiftedKey(bytes[parameter_start..i])) return i + 1;
    const intermediate_start = i;
    // Parameter bytes among the intermediates are out of place, and end
    // nothing.
    while (i < bytes.len and bytes[i] >= 0x20 and bytes[i] <= 0x3f) : (i += 1) {}
    if (i == bytes.len) return null;
    const b = bytes[i];
    if (b < 0x40 or b > 0x7e) return i;
    // Bare CSI M has three arbitrary legacy mouse fields after its final.
    if (b == 'M' and !marked and !parameterised and i == intermediate_start) {
        // The first is the button and 32: a control there is no report's.
        if (i + 1 < bytes.len and bytes[i + 1] < 0x20) return i + 1;
        if (i + 1 + x10_mouse_fields > bytes.len) return null;
        return i + 1 + x10_mouse_fields;
    }
    return i + 1;
}

/// Whether `CSI parameters $` is rxvt's shift with a numbered key, where `$`
/// is the final: the parameters are one decimal number, and rxvt's
/// numbered-key table has a key for it.
fn rxvtShiftedKey(parameters: []const u8) bool {
    if (parameters.len == 0) return false;
    for (parameters) |b| if (b < '0' or b > '9') return false;
    const n = std.fmt.parseInt(u32, parameters, 10) catch return false;
    return switch (n) {
        1...8, 11...15, 17...21, 23...26, 28, 29, 31...34, 42...46 => true,
        else => false,
    };
}

fn frameSs3(bytes: []const u8) ?usize {
    var i: usize = 2;
    while (i < bytes.len and bytes[i] >= 0x30 and bytes[i] <= 0x3f) : (i += 1) {}
    if (i == bytes.len) return null;
    return if (bytes[i] >= 0x40 and bytes[i] <= 0x7e) i + 1 else i;
}

/// BEL and ST terminate strings; a bare ESC starts the next sequence, and
/// CAN and SUB cancel the string they stand in.
fn frameString(bytes: []const u8) ?usize {
    var i: usize = 2;
    while (i < bytes.len) : (i += 1) {
        if (bytes[i] == seq.bel) return i + 1;
        if (bytes[i] == 0x18 or bytes[i] == 0x1a) return i;
        if (bytes[i] == seq.esc) {
            if (i + 1 == bytes.len) return null;
            return if (bytes[i + 1] == '\\') i + 2 else i;
        }
    }
    return null;
}

fn frameShortEscape(bytes: []const u8) ?usize {
    var i: usize = 2;
    while (i < bytes.len and bytes[i] >= 0x20 and bytes[i] <= 0x2f) : (i += 1) {}
    if (i == bytes.len) return null;
    return if (bytes[i] >= 0x30 and bytes[i] <= 0x7e) i + 1 else i;
}

/// The pieces the differential generator builds a stream out of: complete
/// sequences, sequences cut off anywhere they can be cut off, and text.
///
/// Raw bytes find the shapes nobody thought of; these find the shapes
/// everybody did, which is where two framers actually differ.
const framing_pieces = [_][]const u8{
    "\x1b[A",
    "\x1b[[A",
    "\x1b[2$",
    "\x1b[5^",
    "\x1b[3@",
    "\x1b[a",
    "\x1bOa",
    "\x1b[1;5C",
    "\x1b[97:65:97;2:3;65u",
    "\x1b[<0;40;12M",
    "\x1b[M\x20\x21\x21",
    "\x1b[M",
    "\x1b[M\x1b",
    "\x1b[M\x20\x1b",
    "\x1b[M\r",
    "\x1b[200~",
    "\x1b[?2026;1$y",
    "\x1b[4;2$y",
    "\x1b[12;1$y",
    "\x1b[9$y",
    "\x1b[2:1$y",
    "\x1b[\r",
    "\x1bO\r",
    "\x1b[0;0;0;1;0;1_",
    "\x1b[>c",
    "\x1b[?u",
    "\x1b[\x7f",
    "\x1b[1;2;3;4;5;6;7;8;9A",
    "\x1bOP",
    "\x1bO",
    "\x1bO\x01",
    "\x1b[<0;40;1",
    "\x1b[ 1m",
    "\x1b[4 2",
    "\x1b[1;5\r",
    "\x1b[[\r",
    "\x1bO5\r",
    "\x1b((\r",
    "\x1b]52;c;aGk=\x1b\\",
    "\x1b]11;rgb:1c1c/1c1c/1c1c\x07",
    "\x1b]x",
    "\x1b]x\x18",
    "\x1bP+q436f\x1b\\",
    "\x1b_Gi=31;OK\x1b\\",
    "\x1b(B",
    "\x1b(",
    "\x1b\x1b",
    "\x1b",
    "\x1b[",
    "\x1ba",
    "\x1b\xf0\x9f\x99\x82",
    "\xe9\x1b[A",
    "\xe0\x9b",
    "\x1b\xf4\x90",
    "\x1b\xf0\x9f",
    "a",
    "hello",
    "\xc3\xa9",
    "\xc2\x9b",
    "\xf0\x9f\x99\x82",
    "\x7f",
    "\r",
};

test "the two framers agree on the sequences in a stream" {
    // A worked example before the fuzzer: every shape that has ever framed
    // differently, in one stream.
    const bytes = "\x1b[A" ++ "hi" ++ "\x1b[M\x20\x1b\x21" ++ "\x1bOP" ++
        "\x1b]52;c;aGk=\x1b\\" ++ "\x1b]x\x1b[B" ++ "\x1b\x1b[C" ++
        "\x1b(B" ++ "\x1b[\x7f" ++ "\x1b\xf0\x9f\x99\x82";

    var mine: [32]Frame = undefined;
    var theirs: [32]Frame = undefined;
    const parsed = frameWithParser(bytes, &mine);
    const grammar = frameWithGrammar(bytes, &theirs);

    try std.testing.expect(parsed.len >= 9);
    try std.testing.expectEqualSlices(Frame, grammar, parsed);

    // And the frames cover the escapes and nothing else: each one starts on
    // an `ESC` and none overlaps the next.
    var at: usize = 0;
    for (parsed) |frame| {
        try std.testing.expect(frame.start >= at);
        try std.testing.expect(frame.len != 0);
        try std.testing.expectEqual(@as(u8, seq.esc), bytes[frame.start]);
        at = frame.start + frame.len;
    }
}

test "rxvt finals do not change the framing of dollar intermediates" {
    const bytes = "\x1b[2$" ++ "\x1b[5^" ++ "\x1b[3@" ++
        "\x1b[a" ++ "\x1bOa" ++ "\x1b[?2026;1$y" ++
        "\x1b[4;2$y" ++ "\x1b[12;1$y" ++ "\x1b[9$y" ++ "\x1b[2:1$y";
    try std.testing.expectEqual(@as(usize, 10), try checkFraming(bytes));
}

/// Builds one stream out of `chosen`: the high bit of each byte picks a raw
/// byte or a piece of grammar, and the rest picks which piece.
///
/// A stream that is neither only noise nor only well-formed, which is the
/// stream a terminal really sends.
fn buildStream(chosen: []const u8, out: []u8) []u8 {
    var len: usize = 0;
    for (chosen) |pick| {
        if (pick & 0x80 != 0) {
            if (len == out.len) break;
            out[len] = pick & 0x7f;
            len += 1;
            continue;
        }
        const piece = framing_pieces[pick % framing_pieces.len];
        if (len + piece.len > out.len) break;
        @memcpy(out[len..][0..piece.len], piece);
        len += piece.len;
    }
    return out[0..len];
}

/// Frames `bytes` both ways and fails if the two disagree, returning how
/// many sequences they agreed on.
fn checkFraming(bytes: []const u8) !usize {
    var mine: [512]Frame = undefined;
    var theirs: [512]Frame = undefined;
    const parsed = frameWithParser(bytes, &mine);
    const grammar = frameWithGrammar(bytes, &theirs);
    try std.testing.expectEqualSlices(Frame, grammar, parsed);
    return parsed.len;
}

test "fuzz the framing against a second framer" {
    // The property: the recursive-descent parser and the state machine
    // written from the grammar frame the same stream into the same
    // sequences -- the same starts and the same lengths, in the same order.
    // A disagreement is a bug in one of them, and the test does not say
    // which, which is the point: neither is the oracle.
    const fuzz = @import("shakedown");
    const property = struct {
        fn body(_: void, case: *fuzz.Case) !void {
            var picks: [128]u8 = undefined;
            const chosen = fuzz.gen.bytesInto(case.source, &picks);

            var input: [512]u8 = undefined;
            const frames = try checkFraming(buildStream(chosen, &input));
            // The generator really is producing sequences rather than noise.
            if (frames >= 16) case.reached("a stream of many sequences");
            // And the bytes as they came, which the generator would never
            // have put together.
            _ = try checkFraming(chosen);
        }
    };
    try fuzz.check(std.testing.allocator, {}, property.body, .{ .cases = 10_000, .reach = &.{"a stream of many sequences"} });
}

test "rxvt's numbered keys take one bare number, and both framers agree on what is not one" {
    // `$` is the final only after a number that is a key; `1:` is not a bare
    // number, so there `$` is an intermediate and the sequence is not whole.
    try std.testing.expectEqual(@as(usize, 1), try checkFraming("\x1b[1$"));
    try std.testing.expectEqual(@as(usize, 0), try checkFraming("\x1b[1:$"));
}

test "an X10 mouse report is framed whole, not split into keypresses" {
    // The regression this framing exists for: without it the three biased
    // bytes are handed to the key decoder as space, A and A.
    const m = try oneMouse("\x1b[M\x20\x41\x41");
    try std.testing.expectEqual(@as(u32, 0x41 - 32), m.x);
}

test "an X10 mouse report does not swallow what follows it" {
    var storage: [KeyParser.min_buffer]u8 = undefined;
    var parser: KeyParser = .init(&storage);
    var events = parser.feed("\x1b[M\x20\x41\x41hi");

    try std.testing.expectEqual(@as(u32, 0x41 - 32), events.next().?.mouse.y);
    try std.testing.expectEqualStrings("hi", events.next().?.text);
    try std.testing.expectEqual(@as(?Event, null), events.next());
}

test "an X10 mouse report whose fields look like an escape is still one sequence" {
    // A coordinate byte may be any value at all, ESC included, and framing
    // by length is the only thing that gets this right.
    try expectUnhandled("\x1b[M\x20\x1b\x5b");
    // A click at column 227 of the Linux console, and one past xterm's last:
    // no control and C was typed, and no control and space.
    try expectUnhandled("\x1b[M\x20\x03\x21");
    try expectUnhandled("\x1b[M\x20\x00\x21");
}

test "a control behind a bare CSI M is no button, and is read as itself" {
    const cases = [_]struct { next: []const u8, want: Event }{
        .{ .next = "\x1b[201~", .want = .paste_end },
        .{ .next = "\x1b[A", .want = .{ .key = .{ .key = .up } } },
        .{ .next = "\r", .want = .{ .key = .{ .key = .enter } } },
    };
    for (cases) |case| {
        for ([_]bool{ false, true }) |split| {
            var storage: [KeyParser.min_buffer]u8 = undefined;
            var parser: KeyParser = .init(&storage);
            var input: [16]u8 = undefined;
            const bytes = try std.fmt.bufPrint(&input, "\x1b[M{s}", .{case.next});
            var fed: usize = 0;
            if (split) {
                fed = 3;
                var held = parser.feed(bytes[0..fed]);
                try std.testing.expectEqual(@as(?Event, null), held.next());
            }
            var events = parser.feed(bytes[fed..]);
            try std.testing.expectEqualStrings("\x1b[M", events.next().?.unhandled);
            try std.testing.expectEqualDeep(case.want, events.next().?);
            try std.testing.expectEqual(@as(?Event, null), events.next());
        }
    }
}

test "a CSI M that was pasted is no mouse report, and hides no end of the paste" {
    for ([_][]const u8{ "", " ", " !", " \r" }) |behind| {
        var input: [40]u8 = undefined;
        const bytes = try std.fmt.bufPrint(&input, "\x1b[200~x\x1b[M{s}\x1b[201~\x1b[M\x20\x41\x41", .{behind});
        for (0..bytes.len) |cut| {
            var storage: [KeyParser.min_buffer]u8 = undefined;
            var parser: KeyParser = .init(&storage);
            var starts: usize = 0;
            var ends: usize = 0;
            var pasted: usize = 0;
            var reports: usize = 0;
            for ([_][]const u8{ bytes[0..cut], bytes[cut..] }) |read| {
                var events = parser.feed(read);
                while (events.next()) |event| switch (event) {
                    .paste_start => starts += 1,
                    .paste_end => ends += 1,
                    .unhandled => |whole| {
                        try std.testing.expectEqualStrings("\x1b[M", whole);
                        pasted += 1;
                    },
                    // Behind the paste a report is one again.
                    .mouse => {
                        try std.testing.expectEqual(@as(usize, 1), ends);
                        reports += 1;
                    },
                    else => try std.testing.expectEqual(@as(usize, 0), ends),
                };
            }
            try std.testing.expectEqual([_]usize{ 1, 1, 1, 1 }, .{ starts, ends, pasted, reports });
        }
    }
}

test "a sequence with a private marker out of place is no key, report or reply" {
    for ([_][]const u8{ "\x1b[1;?A", "\x1b[1;5>A", "\x1b[<0;1;<2M", "\x1b[??1;2c", "\x1b[?1;?2c", "\x1b[?6;?1R", "\x1b[?996;?1n", "\x1b[?997;?1n" }) |bytes| {
        try expectUnhandled(bytes);
    }
}

test "a parser that is reset is in no paste" {
    var storage: [KeyParser.min_buffer]u8 = undefined;
    var parser: KeyParser = .init(&storage);
    var events = parser.feed("\x1b[200~");
    try std.testing.expectEqual(Event.paste_start, events.next().?);
    parser.reset();
    events = parser.feed("\x1b[M\x20\x41\x41");
    try std.testing.expectEqual(@as(u32, 0x41 - 32), events.next().?.mouse.x);
}

test "an X10 mouse report split across reads is held until it is whole" {
    var storage: [KeyParser.min_buffer]u8 = undefined;
    var parser: KeyParser = .init(&storage);

    const whole = "\x1b[M\x20\x41\x41";
    var split: usize = 1;
    while (split < whole.len) : (split += 1) {
        parser.reset();
        var first = parser.feed(whole[0..split]);
        try std.testing.expectEqual(@as(?Event, null), first.next());
        try std.testing.expectEqual(split, parser.pending().len);

        var second = parser.feed(whole[split..]);
        try std.testing.expectEqual(@as(u32, 0x41 - 32), second.next().?.mouse.x);
        try std.testing.expectEqual(@as(?Event, null), second.next());
    }
}

test "a CSI M carrying parameters is not an X10 report" {
    // With parameters it is delete-lines, which a terminal never sends as
    // input -- so it is framed by its final byte and handed back.
    try expectUnhandled("\x1b[2M");
}

test "an in-band resize report decodes to its size" {
    const event = one("\x1b[48;24;80;384;640t").?;
    try std.testing.expectEqual(@as(u32, 24), event.resize.rows);
    try std.testing.expectEqual(@as(u32, 80), event.resize.cols);
    try std.testing.expectEqual(@as(u32, 384), event.resize.ypixels);
    try std.testing.expectEqual(@as(u32, 640), event.resize.xpixels);
}

test "an in-band resize report without pixels leaves them zero" {
    const event = one("\x1b[48;24;80t").?;
    try std.testing.expectEqual(@as(u32, 24), event.resize.rows);
    try std.testing.expectEqual(@as(u32, 80), event.resize.cols);
    try std.testing.expectEqual(@as(u32, 0), event.resize.ypixels);
    try std.testing.expectEqual(@as(u32, 0), event.resize.xpixels);
}

test "a window report that is not the in-band resize is read as a size" {
    // Every other CSI t with a size is a reply to something the program
    // asked for, and comes out as that answer.
    try expectReply("\x1b[8;24;80t", .window_size);
    try expectReply("\x1b[6;16;8t", .window_size);
    try expectUnhandled("\x1b[t");
    // 48 with too few or too many fields is not a report this parser claims.
    try expectUnhandled("\x1b[48;24t");
    try expectUnhandled("\x1b[48;24;80;384;640;1t");
}

test "a resize report arrives among keys without disturbing them" {
    var buffer: [8]Event = undefined;
    const events = collect("a\x1b[48;24;80tb", &buffer);
    try std.testing.expectEqual(@as(usize, 3), events.len);
    try std.testing.expectEqual(Key{ .char = 'a' }, events[0].key.key);
    try std.testing.expectEqual(@as(u32, 80), events[1].resize.cols);
    try std.testing.expectEqual(Key{ .char = 'b' }, events[2].key.key);
}

//=========================================================================
// Win32 input mode, DEC private mode 9001.
//=========================================================================

/// Every key win32 input mode names by its virtual key, with the sequence a
/// terminal writes for it and the key it stands for.
const win32_named = [_]struct { bytes: []const u8, vk: u16, key: Key }{
    .{ .bytes = "\x1b[8;0;0;1;0;1_", .vk = 8, .key = Key.backspace },
    .{ .bytes = "\x1b[9;0;0;1;0;1_", .vk = 9, .key = Key.tab },
    .{ .bytes = "\x1b[12;0;0;1;0;1_", .vk = 12, .key = Key.kp_begin },
    .{ .bytes = "\x1b[13;0;0;1;0;1_", .vk = 13, .key = Key.enter },
    .{ .bytes = "\x1b[16;0;0;1;0;1_", .vk = 16, .key = Key.left_shift },
    .{ .bytes = "\x1b[17;0;0;1;0;1_", .vk = 17, .key = Key.left_ctrl },
    .{ .bytes = "\x1b[18;0;0;1;0;1_", .vk = 18, .key = Key.left_alt },
    .{ .bytes = "\x1b[19;0;0;1;0;1_", .vk = 19, .key = Key.pause },
    .{ .bytes = "\x1b[20;0;0;1;0;1_", .vk = 20, .key = Key.caps_lock },
    .{ .bytes = "\x1b[27;0;0;1;0;1_", .vk = 27, .key = Key.escape },
    .{ .bytes = "\x1b[32;0;0;1;0;1_", .vk = 32, .key = Key{ .char = ' ' } },
    .{ .bytes = "\x1b[33;0;0;1;0;1_", .vk = 33, .key = Key.page_up },
    .{ .bytes = "\x1b[34;0;0;1;0;1_", .vk = 34, .key = Key.page_down },
    .{ .bytes = "\x1b[35;0;0;1;0;1_", .vk = 35, .key = Key.end },
    .{ .bytes = "\x1b[36;0;0;1;0;1_", .vk = 36, .key = Key.home },
    .{ .bytes = "\x1b[37;0;0;1;0;1_", .vk = 37, .key = Key.left },
    .{ .bytes = "\x1b[38;0;0;1;0;1_", .vk = 38, .key = Key.up },
    .{ .bytes = "\x1b[39;0;0;1;0;1_", .vk = 39, .key = Key.right },
    .{ .bytes = "\x1b[40;0;0;1;0;1_", .vk = 40, .key = Key.down },
    .{ .bytes = "\x1b[44;0;0;1;0;1_", .vk = 44, .key = Key.print_screen },
    .{ .bytes = "\x1b[45;0;0;1;0;1_", .vk = 45, .key = Key.insert },
    .{ .bytes = "\x1b[46;0;0;1;0;1_", .vk = 46, .key = Key.delete },
    .{ .bytes = "\x1b[91;0;0;1;0;1_", .vk = 91, .key = Key.left_super },
    .{ .bytes = "\x1b[92;0;0;1;0;1_", .vk = 92, .key = Key.right_super },
    .{ .bytes = "\x1b[93;0;0;1;0;1_", .vk = 93, .key = Key.menu },
    .{ .bytes = "\x1b[96;0;0;1;0;1_", .vk = 96, .key = Key.kp_0 },
    .{ .bytes = "\x1b[97;0;0;1;0;1_", .vk = 97, .key = Key.kp_1 },
    .{ .bytes = "\x1b[98;0;0;1;0;1_", .vk = 98, .key = Key.kp_2 },
    .{ .bytes = "\x1b[99;0;0;1;0;1_", .vk = 99, .key = Key.kp_3 },
    .{ .bytes = "\x1b[100;0;0;1;0;1_", .vk = 100, .key = Key.kp_4 },
    .{ .bytes = "\x1b[101;0;0;1;0;1_", .vk = 101, .key = Key.kp_5 },
    .{ .bytes = "\x1b[102;0;0;1;0;1_", .vk = 102, .key = Key.kp_6 },
    .{ .bytes = "\x1b[103;0;0;1;0;1_", .vk = 103, .key = Key.kp_7 },
    .{ .bytes = "\x1b[104;0;0;1;0;1_", .vk = 104, .key = Key.kp_8 },
    .{ .bytes = "\x1b[105;0;0;1;0;1_", .vk = 105, .key = Key.kp_9 },
    .{ .bytes = "\x1b[106;0;0;1;0;1_", .vk = 106, .key = Key.kp_multiply },
    .{ .bytes = "\x1b[107;0;0;1;0;1_", .vk = 107, .key = Key.kp_add },
    .{ .bytes = "\x1b[108;0;0;1;0;1_", .vk = 108, .key = Key.kp_separator },
    .{ .bytes = "\x1b[109;0;0;1;0;1_", .vk = 109, .key = Key.kp_subtract },
    .{ .bytes = "\x1b[110;0;0;1;0;1_", .vk = 110, .key = Key.kp_decimal },
    .{ .bytes = "\x1b[111;0;0;1;0;1_", .vk = 111, .key = Key.kp_divide },
    .{ .bytes = "\x1b[112;0;0;1;0;1_", .vk = 112, .key = Key{ .f = 1 } },
    .{ .bytes = "\x1b[113;0;0;1;0;1_", .vk = 113, .key = Key{ .f = 2 } },
    .{ .bytes = "\x1b[114;0;0;1;0;1_", .vk = 114, .key = Key{ .f = 3 } },
    .{ .bytes = "\x1b[115;0;0;1;0;1_", .vk = 115, .key = Key{ .f = 4 } },
    .{ .bytes = "\x1b[116;0;0;1;0;1_", .vk = 116, .key = Key{ .f = 5 } },
    .{ .bytes = "\x1b[117;0;0;1;0;1_", .vk = 117, .key = Key{ .f = 6 } },
    .{ .bytes = "\x1b[118;0;0;1;0;1_", .vk = 118, .key = Key{ .f = 7 } },
    .{ .bytes = "\x1b[119;0;0;1;0;1_", .vk = 119, .key = Key{ .f = 8 } },
    .{ .bytes = "\x1b[120;0;0;1;0;1_", .vk = 120, .key = Key{ .f = 9 } },
    .{ .bytes = "\x1b[121;0;0;1;0;1_", .vk = 121, .key = Key{ .f = 10 } },
    .{ .bytes = "\x1b[122;0;0;1;0;1_", .vk = 122, .key = Key{ .f = 11 } },
    .{ .bytes = "\x1b[123;0;0;1;0;1_", .vk = 123, .key = Key{ .f = 12 } },
    .{ .bytes = "\x1b[124;0;0;1;0;1_", .vk = 124, .key = Key{ .f = 13 } },
    .{ .bytes = "\x1b[125;0;0;1;0;1_", .vk = 125, .key = Key{ .f = 14 } },
    .{ .bytes = "\x1b[126;0;0;1;0;1_", .vk = 126, .key = Key{ .f = 15 } },
    .{ .bytes = "\x1b[127;0;0;1;0;1_", .vk = 127, .key = Key{ .f = 16 } },
    .{ .bytes = "\x1b[128;0;0;1;0;1_", .vk = 128, .key = Key{ .f = 17 } },
    .{ .bytes = "\x1b[129;0;0;1;0;1_", .vk = 129, .key = Key{ .f = 18 } },
    .{ .bytes = "\x1b[130;0;0;1;0;1_", .vk = 130, .key = Key{ .f = 19 } },
    .{ .bytes = "\x1b[131;0;0;1;0;1_", .vk = 131, .key = Key{ .f = 20 } },
    .{ .bytes = "\x1b[132;0;0;1;0;1_", .vk = 132, .key = Key{ .f = 21 } },
    .{ .bytes = "\x1b[133;0;0;1;0;1_", .vk = 133, .key = Key{ .f = 22 } },
    .{ .bytes = "\x1b[134;0;0;1;0;1_", .vk = 134, .key = Key{ .f = 23 } },
    .{ .bytes = "\x1b[135;0;0;1;0;1_", .vk = 135, .key = Key{ .f = 24 } },
    .{ .bytes = "\x1b[144;0;0;1;0;1_", .vk = 144, .key = Key.num_lock },
    .{ .bytes = "\x1b[145;0;0;1;0;1_", .vk = 145, .key = Key.scroll_lock },
    .{ .bytes = "\x1b[160;0;0;1;0;1_", .vk = 160, .key = Key.left_shift },
    .{ .bytes = "\x1b[161;0;0;1;0;1_", .vk = 161, .key = Key.right_shift },
    .{ .bytes = "\x1b[162;0;0;1;0;1_", .vk = 162, .key = Key.left_ctrl },
    .{ .bytes = "\x1b[163;0;0;1;0;1_", .vk = 163, .key = Key.right_ctrl },
    .{ .bytes = "\x1b[164;0;0;1;0;1_", .vk = 164, .key = Key.left_alt },
    .{ .bytes = "\x1b[165;0;0;1;0;1_", .vk = 165, .key = Key.right_alt },
    .{ .bytes = "\x1b[173;0;0;1;0;1_", .vk = 173, .key = Key.mute_volume },
    .{ .bytes = "\x1b[174;0;0;1;0;1_", .vk = 174, .key = Key.lower_volume },
    .{ .bytes = "\x1b[175;0;0;1;0;1_", .vk = 175, .key = Key.raise_volume },
    .{ .bytes = "\x1b[176;0;0;1;0;1_", .vk = 176, .key = Key.media_track_next },
    .{ .bytes = "\x1b[177;0;0;1;0;1_", .vk = 177, .key = Key.media_track_previous },
    .{ .bytes = "\x1b[178;0;0;1;0;1_", .vk = 178, .key = Key.media_stop },
    .{ .bytes = "\x1b[179;0;0;1;0;1_", .vk = 179, .key = Key.media_play_pause },
};

test "win32 input mode names every key its virtual keys can name" {
    for (win32_named) |case| {
        const ev = oneKey(case.bytes) orelse return error.TestExpectedEqual;
        try std.testing.expectEqual(case.key, ev.key);
        try std.testing.expectEqual(Modifiers{}, ev.mods);
        try std.testing.expectEqual(Kind.press, ev.kind);
        try std.testing.expectEqualStrings("", ev.text());
    }
}

test "win32 input mode carries every modifier combination the encoding has" {
    // The three modifiers a `dwControlKeyState` can hold, and the eight
    // combinations of them. There is no bit for super, hyper or meta: the
    // Windows key reaches a console as a key, never as a state.
    const shift = 0x0010;
    const alt = 0x0002;
    const ctrl = 0x0008;

    var buffer: [64]u8 = undefined;
    for (win32_named) |case| {
        for (0..8) |combination| {
            var state: u32 = 0;
            if (combination & 1 != 0) state |= shift;
            if (combination & 2 != 0) state |= alt;
            if (combination & 4 != 0) state |= ctrl;

            // A keypad digit with Alt and nothing else is a digit of an
            // Alt composition, and is held back rather than reported; see
            // `win32.State`.
            const composing = state == alt and case.vk >= 0x60 and case.vk <= 0x69;
            if (composing) continue;

            const bytes = try std.mem.print(
                &buffer,
                "\x1b[{d};0;0;1;{d};1_",
                .{ case.vk, state },
            );
            const ev = oneKey(bytes) orelse return error.TestExpectedEqual;
            try std.testing.expectEqual(case.key, ev.key);
            try std.testing.expectEqual(combination & 1 != 0, ev.mods.shift);
            try std.testing.expectEqual(combination & 2 != 0, ev.mods.alt);
            try std.testing.expectEqual(combination & 4 != 0, ev.mods.ctrl);
            try std.testing.expect(!ev.mods.super and !ev.mods.hyper and !ev.mods.meta);
        }
    }
}

test "win32 input mode reads the right alt and right control bits too" {
    // AltGr is the one that matters: a console reports it as right alt and
    // left control at once.
    const altgr = oneKey("\x1b[65;0;0;1;9;1_").?;
    try std.testing.expect(altgr.mods.alt and altgr.mods.ctrl);

    const right_ctrl = oneKey("\x1b[37;0;0;1;4;1_").?;
    try std.testing.expect(right_ctrl.mods.ctrl and !right_ctrl.mods.alt);

    const right_alt = oneKey("\x1b[37;0;0;1;1;1_").?;
    try std.testing.expect(right_alt.mods.alt and !right_alt.mods.ctrl);
}

test "win32 input mode reports the lock states as lock states" {
    const caps = oneKey("\x1b[37;0;0;1;128;1_").?;
    try std.testing.expect(caps.mods.caps_lock and !caps.mods.shift);

    const num = oneKey("\x1b[37;0;0;1;32;1_").?;
    try std.testing.expect(num.mods.num_lock);

    // Scroll lock has a bit in the state and no field in `Modifiers`, so it
    // is read and dropped rather than turned into something else.
    const scroll = oneKey("\x1b[37;0;0;1;64;1_").?;
    try std.testing.expectEqual(Modifiers{}, scroll.mods);
}

test "win32 input mode takes the character when the key produced one" {
    const lower = oneKey("\x1b[65;30;97;1;0;1_").?;
    try std.testing.expectEqual(Key{ .char = 'a' }, lower.key);
    try std.testing.expectEqualStrings("a", lower.text());

    // Shift has already been applied to the character, as it has in a byte
    // stream, so the key is the capital and the text is too.
    const upper = oneKey("\x1b[65;30;65;1;16;1_").?;
    try std.testing.expectEqual(Key{ .char = 'A' }, upper.key);
    try std.testing.expect(upper.mods.shift);
    try std.testing.expectEqualStrings("A", upper.text());

    // A character outside ASCII arrives as its code unit and comes out as
    // UTF-8, which is what every other path here produces.
    const pound = oneKey("\x1b[0;0;163;1;0;1_").?;
    try std.testing.expectEqual(Key{ .char = 0xa3 }, pound.key);
    try std.testing.expectEqualStrings("\u{a3}", pound.text());
}

test "win32 input mode folds a control code back into the key that made it" {
    // Control and A is the letter with `Modifiers.ctrl`, which is what the
    // legacy path and the kitty path both report.
    const ctrl_a = oneKey("\x1b[65;30;1;1;8;1_").?;
    try std.testing.expectEqual(Key{ .char = 'a' }, ctrl_a.key);
    try std.testing.expect(ctrl_a.mods.ctrl);
    try std.testing.expectEqualStrings("", ctrl_a.text());

    // Backspace sends a control code as its character, and is still the key.
    const back = oneKey("\x1b[8;14;8;1;0;1_").?;
    try std.testing.expectEqual(Key.backspace, back.key);
    try std.testing.expect(!back.mods.ctrl);

    // Control and backspace sends DEL, and is still backspace.
    const ctrl_back = oneKey("\x1b[8;14;127;1;8;1_").?;
    try std.testing.expectEqual(Key.backspace, ctrl_back.key);
    try std.testing.expect(ctrl_back.mods.ctrl);

    // Enter, escape and tab agree with themselves whichever field names them.
    try std.testing.expectEqual(Key.enter, oneKey("\x1b[13;28;13;1;0;1_").?.key);
    try std.testing.expectEqual(Key.escape, oneKey("\x1b[27;1;27;1;0;1_").?.key);
    try std.testing.expectEqual(Key.tab, oneKey("\x1b[9;15;9;1;0;1_").?.key);

    // A key with no name whose character is a control code is read as that
    // control code, exactly as the byte would be.
    const ctrl_bracket = oneKey("\x1b[219;26;27;1;8;1_").?;
    try std.testing.expectEqual(Key.escape, ctrl_bracket.key);
}

test "win32 input mode uses the documented default for every missing field" {
    // Vk alone: everything else defaults, and `Kd` defaults to a key coming
    // up, which is dropped unless the caller asked for it.
    var storage: [KeyParser.min_buffer]u8 = undefined;
    var quiet: KeyParser = .init(&storage);
    var none = quiet.feed("\x1b[37_");
    try std.testing.expectEqual(@as(?Event, null), none.next());

    var loud: KeyParser = .init(&storage);
    loud.report_key_up = true;
    var events = loud.feed("\x1b[37_");
    const ev = events.next().?.key;
    try std.testing.expectEqual(Key.left, ev.key);
    try std.testing.expectEqual(Kind.release, ev.kind);
    try std.testing.expectEqual(Modifiers{}, ev.mods);

    // Empty fields are the same as absent ones.
    const typed = oneKey("\x1b[;;97;1_").?;
    try std.testing.expectEqual(Key{ .char = 'a' }, typed.key);
    try std.testing.expectEqual(Kind.press, typed.kind);
}

test "win32 input mode drops the key coming up unless it is asked for" {
    var storage: [KeyParser.min_buffer]u8 = undefined;
    var quiet: KeyParser = .init(&storage);

    // A whole keystroke: down then up. Only the down is reported, and the key
    // after it still arrives.
    var events = quiet.feed("\x1b[65;30;97;1;0;1_\x1b[65;30;97;0;0;1_b");
    try std.testing.expectEqual(Key{ .char = 'a' }, events.next().?.key.key);
    try std.testing.expectEqual(Key{ .char = 'b' }, events.next().?.key.key);
    try std.testing.expectEqual(@as(?Event, null), events.next());

    var loud: KeyParser = .init(&storage);
    loud.report_key_up = true;
    var both = loud.feed("\x1b[65;30;97;1;0;1_\x1b[65;30;97;0;0;1_");
    try std.testing.expectEqual(Kind.press, both.next().?.key.kind);
    try std.testing.expectEqual(Kind.release, both.next().?.key.kind);
    try std.testing.expectEqual(@as(?Event, null), both.next());
}

test "win32 input mode reports a key coming up once, whatever its repeat count" {
    var storage: [KeyParser.min_buffer]u8 = undefined;
    var parser: KeyParser = .init(&storage);
    parser.report_key_up = true;
    var events = parser.feed("\x1b[65;30;97;0;0;3_b");
    const up = events.next().?.key;
    try std.testing.expectEqual(Key{ .char = 'a' }, up.key);
    try std.testing.expectEqual(Kind.release, up.kind);
    try std.testing.expectEqual(Key{ .char = 'b' }, events.next().?.key.key);
    try std.testing.expectEqual(@as(?Event, null), events.next());
}

test "win32 input mode expands a repeat count into that many keys" {
    var buffer: [8]Event = undefined;
    const events = collect("\x1b[65;30;97;1;0;3_", &buffer);
    try std.testing.expectEqual(@as(usize, 3), events.len);

    // The first is the press and the rest are repeats, which is what the
    // kitty protocol calls the same thing.
    try std.testing.expectEqual(Kind.press, events[0].key.kind);
    try std.testing.expectEqual(Kind.repeat, events[1].key.kind);
    try std.testing.expectEqual(Kind.repeat, events[2].key.kind);
    for (events) |event| {
        try std.testing.expectEqual(Key{ .char = 'a' }, event.key.key);
        try std.testing.expectEqualStrings("a", event.key.text());
    }

    // A count of one, and an absent count, are one key.
    try std.testing.expectEqual(@as(usize, 1), collect("\x1b[65;30;97;1;0;1_", &buffer).len);
    try std.testing.expectEqual(@as(usize, 1), collect("\x1b[65;30;97;1;0_", &buffer).len);
    try std.testing.expectEqual(@as(usize, 1), collect("\x1b[65;30;97;1;0;0_", &buffer).len);
}

test "a repeated key and the key after it arrive in the order they were typed" {
    var buffer: [8]Event = undefined;
    const events = collect("\x1b[65;30;97;1;0;2_b", &buffer);
    try std.testing.expectEqual(@as(usize, 3), events.len);
    try std.testing.expectEqual(Key{ .char = 'a' }, events[0].key.key);
    try std.testing.expectEqual(Key{ .char = 'a' }, events[1].key.key);
    try std.testing.expectEqual(Key{ .char = 'b' }, events[2].key.key);
}

test "reset throws away the repeats a win32 sequence still owed" {
    var storage: [KeyParser.min_buffer]u8 = undefined;
    var parser: KeyParser = .init(&storage);

    var events = parser.feed("\x1b[65;30;97;1;0;9_");
    try std.testing.expectEqual(Key{ .char = 'a' }, events.next().?.key.key);
    parser.reset();

    var after = parser.feed("b");
    try std.testing.expectEqual(Key{ .char = 'b' }, after.next().?.key.key);
    try std.testing.expectEqual(@as(?Event, null), after.next());
}

test "a win32 sequence split across feeds is one key when it is whole" {
    var storage: [KeyParser.min_buffer]u8 = undefined;
    var parser: KeyParser = .init(&storage);

    const whole = "\x1b[65;30;97;1;0;1_";
    for (whole[0 .. whole.len - 1]) |byte| {
        var partial = parser.feed(&[_]u8{byte});
        try std.testing.expectEqual(@as(?Event, null), partial.next());
    }
    var events = parser.feed(whole[whole.len - 1 ..]);
    try std.testing.expectEqual(Key{ .char = 'a' }, events.next().?.key.key);
    try std.testing.expectEqual(@as(?Event, null), events.next());
}

test "a win32 sequence this parser cannot read comes back whole" {
    const rejected = [_][]const u8{
        "\x1b[_", // every field defaulted, which names no key
        "\x1b[0;0;0;1;0;1_", // the same, spelled out
        "\x1b[65536;0;0;1;0;1_", // a virtual key too large for its field
        "\x1b[0;65536;0;1;0;1_", // a scan code too large for its field
        "\x1b[0;0;65536;1;0;1_", // a character too large for its field
        "\x1b[65;0;97;1;0;65536_", // a repeat count too large for its field
        "\x1b[65;0;97;1;0;1;1_", // a field too many
    };
    for (rejected) |bytes| try expectUnhandled(bytes);
}

test "win32 input mode pairs the halves of a character outside the basic plane" {
    // A console sends an astral character as two records, each carrying half
    // a UTF-16 surrogate pair. Neither half is a codepoint; together they
    // are one key.
    var storage: [KeyParser.min_buffer]u8 = undefined;
    var parser: KeyParser = .init(&storage);

    var first = parser.feed("\x1b[0;0;55357;1;0;1_");
    try std.testing.expectEqual(@as(?Event, null), first.next());

    var second = parser.feed("\x1b[0;0;56898;1;0;1_");
    const ev = second.next().?.key;
    try std.testing.expectEqual(Key{ .char = 0x1f642 }, ev.key);
    try std.testing.expectEqualStrings("\u{1f642}", ev.text());
    try std.testing.expectEqual(@as(?Event, null), second.next());
}

test "win32 input mode drops a surrogate half that never found its other" {
    var storage: [KeyParser.min_buffer]u8 = undefined;
    var parser: KeyParser = .init(&storage);

    // A high half, then an ordinary key: the half goes, the key arrives.
    var events = parser.feed("\x1b[0;0;55357;1;0;1_\x1b[65;0;97;1;0;1_");
    try std.testing.expectEqual(Key{ .char = 'a' }, events.next().?.key.key);
    try std.testing.expectEqual(@as(?Event, null), events.next());

    // A low half with nothing in front of it is not a key either.
    var alone = parser.feed("\x1b[0;0;56898;1;0;1_\x1b[65;0;97;1;0;1_");
    try std.testing.expectEqual(Key{ .char = 'a' }, alone.next().?.key.key);
    try std.testing.expectEqual(@as(?Event, null), alone.next());
}

test "win32 input mode reads the character composed with Alt and the keypad" {
    // The keypad digits carry nothing and are held; the character arrives on
    // the Alt key coming up, and is a press, because what happened is that
    // the user typed a character.
    var storage: [KeyParser.min_buffer]u8 = undefined;
    var parser: KeyParser = .init(&storage);

    const alt = 0x0002;
    var buffer: [128]u8 = undefined;
    const digits = try std.mem.print(
        &buffer,
        "\x1b[18;0;0;1;{d};1_\x1b[97;0;0;1;{d};1_\x1b[103;0;0;1;{d};1_",
        .{ alt, alt, alt },
    );
    var held = parser.feed(digits);
    // The Alt key going down is a keypress like any other; the two keypad
    // digits after it are not.
    try std.testing.expectEqual(Key.left_alt, held.next().?.key.key);
    try std.testing.expectEqual(@as(?Event, null), held.next());

    // `VK_MENU` coming up, carrying the composed character.
    var composed = parser.feed("\x1b[18;0;233;0;0;1_");
    const ev = composed.next().?.key;
    try std.testing.expectEqual(Key{ .char = 0xe9 }, ev.key);
    try std.testing.expectEqual(Kind.press, ev.kind);
    try std.testing.expectEqualStrings("\u{e9}", ev.text());
    try std.testing.expect(!ev.mods.alt);
    try std.testing.expectEqual(@as(?Event, null), composed.next());
}

test "win32 input mode reads a control code composed with Alt as the key it names" {
    const enter = oneKey("\x1b[18;56;13;0;0;1_").?;
    try std.testing.expectEqual(Key.enter, enter.key);
    try std.testing.expectEqual(Kind.press, enter.kind);
    try std.testing.expectEqualStrings("", enter.text());
}

test "AltGr astral text in win32 input mode keeps the character" {
    var storage: [KeyParser.min_buffer]u8 = undefined;
    var parser: KeyParser = .init(&storage);
    // UTF-16 U+1F600 with RIGHT_ALT_PRESSED | LEFT_CTRL_PRESSED (9).
    var high = parser.feed("\x1b[0;0;55357;1;9;1_");
    try std.testing.expectEqual(@as(?Event, null), high.next());
    var low = parser.feed("\x1b[0;0;56832;1;9;1_");
    const event = low.next().?.key;
    try std.testing.expectEqual(Key{ .char = 0x1f600 }, event.key);
    try std.testing.expectEqual(Modifiers{}, event.mods);
    try std.testing.expectEqualStrings("\xf0\x9f\x98\x80", event.text());
    try std.testing.expectEqual(@as(?Event, null), low.next());
}

test "win32 input mode reads AltGr as the character, not as control and alt" {
    // AltGr sets the right-Alt bit and a control bit together, which is what
    // control and alt look like. The character is what tells them apart: a
    // chord produces none, a layout's third level does.
    const right_alt = 0x0001;
    const left_ctrl = 0x0008;

    var buffer: [64]u8 = undefined;
    const altgr = try std.mem.print(
        &buffer,
        "\x1b[81;0;64;1;{d};1_",
        .{right_alt | left_ctrl},
    );
    const ev = oneKey(altgr).?;
    try std.testing.expectEqual(Key{ .char = '@' }, ev.key);
    try std.testing.expect(!ev.mods.alt and !ev.mods.ctrl);
    try std.testing.expectEqualStrings("@", ev.text());

    // The same bits with no character are still control and alt.
    const chord = try std.mem.print(
        &buffer,
        "\x1b[112;0;0;1;{d};1_",
        .{right_alt | left_ctrl},
    );
    const held = oneKey(chord).?;
    try std.testing.expectEqual(Key{ .f = 1 }, held.key);
    try std.testing.expect(held.mods.alt and held.mods.ctrl);

    // And left alt with control is control and alt however it is spelled.
    const left_alt = 0x0002;
    const both = try std.mem.print(
        &buffer,
        "\x1b[81;0;64;1;{d};1_",
        .{left_alt | left_ctrl},
    );
    const plain = oneKey(both).?;
    try std.testing.expect(plain.mods.alt and plain.mods.ctrl);
}

test "a win32 sequence and a console record decode to the same key" {
    // The two shapes share one virtual-key table, and this is what says so:
    // the same fields, read from a sequence and from a record, are one key.
    var buffer: [64]u8 = undefined;
    for (win32_named) |case| {
        for ([_]u32{ 0, 0x10, 0x08, 0x02, 0x1a, 0x80 }) |state| {
            // A keypad digit with Alt alone held is a digit of a
            // composition in both shapes, and neither reports it.
            if (state == 0x02 and case.vk >= 0x60 and case.vk <= 0x69) continue;

            const bytes = try std.mem.print(
                &buffer,
                "\x1b[{d};0;0;1;{d};1_",
                .{ case.vk, state },
            );
            const from_bytes = oneKey(bytes) orelse return error.TestExpectedEqual;
            var records: win32.Decoder = .{};
            var events = records.feed(.{ .key = .{
                .key_down = true,
                .virtual_key_code = case.vk,
                .control_key_state = state,
            } });
            const from_record = events.next() orelse records.flush() orelse return error.TestExpectedEqual;
            try std.testing.expectEqual(from_bytes, from_record.key);
        }
    }

    // And with a character in the field, where the layout has already been
    // applied and the text comes with it.
    const typed = oneKey("\x1b[65;30;97;1;0;1_").?;
    var typed_records: win32.Decoder = .{};
    var typed_events = typed_records.feed(.{ .key = .{
        .key_down = true,
        .virtual_key_code = 'A',
        .virtual_scan_code = 30,
        .unicode_char = 'a',
    } });
    const recorded = typed_events.next().?;
    try std.testing.expectEqual(typed, recorded.key);
}

test "the unsided Ctrl and Alt are the right-hand keys when the enhanced bit says so, as sequence and as record" {
    // VK_CONTROL and VK_MENU with ENHANCED_KEY (0x100) are the right-hand
    // keys, and the right Ctrl or Alt state bit comes with them; without the
    // bit they are the left ones. VK_SHIFT has no enhanced one.
    const cases = [_]struct { vk: u16, state: u32, key: Key }{
        .{ .vk = 0x11, .state = 0x0100 | 0x0004, .key = .right_ctrl },
        .{ .vk = 0x11, .state = 0x0008, .key = .left_ctrl },
        .{ .vk = 0x12, .state = 0x0100 | 0x0001, .key = .right_alt },
        .{ .vk = 0x12, .state = 0x0002, .key = .left_alt },
        .{ .vk = 0x10, .state = 0x0100 | 0x0010, .key = .left_shift },
    };
    var buffer: [64]u8 = undefined;
    for (cases) |case| {
        const bytes = try std.mem.print(&buffer, "\x1b[{d};0;0;1;{d};1_", .{ case.vk, case.state });
        const from_bytes = oneKey(bytes) orelse return error.TestExpectedEqual;
        try std.testing.expectEqual(case.key, from_bytes.key);
        var records: win32.Decoder = .{};
        var events = records.feed(.{ .key = .{
            .key_down = true,
            .virtual_key_code = case.vk,
            .control_key_state = case.state,
        } });
        const from_record = events.next() orelse records.flush() orelse return error.TestExpectedEqual;
        try std.testing.expectEqual(from_bytes, from_record.key);
    }
}

test "fuzz the win32 input mode decoder" {
    // The property: arbitrary bytes shaped like this sequence never panic,
    // never read past the end, and never produce a key whose text is not
    // valid UTF-8 -- with the key-up half both dropped and reported, because
    // that flag is the one thing that changes which events come out.
    const fuzz = @import("shakedown");
    const examples = [_][]const u8{
        "\x1b[65;30;97;1;0;1_",
        "\x1b[65;30;97;0;0;1_",
        "\x1b[65;30;97;1;0;3_",
        "\x1b[37;0;0;1;16;1_",
        "\x1b[112;0;0;1;8;1_",
        "\x1b[;;;;;_",
        "\x1b[_",
        "\x1b[0;0;55357;1;0;1_",
        "\x1b[65536;0;0;1;0;1_",
        "\x1b[65;0;97;1;0;65535_",
        "\x1b[65;0;97;1;0;1;1_",
        "\x1b[65;30;97;1;0;2_b",
    };
    const property = struct {
        fn holds(bytes: []const u8) !void {
            for ([_]bool{ false, true }) |key_up| {
                var storage: [KeyParser.min_buffer]u8 = undefined;
                var parser: KeyParser = .init(&storage);
                parser.report_key_up = key_up;

                var events = parser.feed(bytes);
                var seen: usize = 0;
                while (events.next()) |event| {
                    seen += 1;
                    // A repeat count is bounded by the field it came from, so
                    // one sequence cannot spin forever.
                    if (seen > 1024 * 1024) return error.TestUnexpectedResult;
                    switch (event) {
                        .key => |ev| {
                            try std.testing.expect(std.unicode.utf8ValidateSlice(ev.text()));
                            if (!key_up) try std.testing.expect(ev.kind != .release);
                        },
                        .unhandled => |slice| {
                            try std.testing.expect(slice.len <= storage.len);
                        },
                        else => {},
                    }
                }
                _ = parser.flush();
                try std.testing.expectEqual(@as(usize, 0), parser.pending().len);
            }
        }

        fn body(_: void, case: *fuzz.Case) !void {
            var input: [128]u8 = undefined;
            try holds(fuzz.gen.mutated(case.source, &input, &examples));
        }
    };
    for (examples) |example| try property.holds(example);
    try fuzz.check(std.testing.allocator, {}, property.body, .{});
}

test "a colour scheme report decodes to the scheme it names" {
    try std.testing.expectEqual(ColorScheme.dark, one("\x1b[?997;1n").?.color_scheme);
    try std.testing.expectEqual(ColorScheme.light, one("\x1b[?997;2n").?.color_scheme);
}

test "a colour scheme report arrives in among the keys" {
    var storage: [8]Event = undefined;
    const events = collect("a\x1b[?997;2nb", &storage);
    try std.testing.expectEqual(@as(usize, 3), events.len);
    try std.testing.expectEqual(Key{ .char = 'a' }, events[0].key.key);
    try std.testing.expectEqual(ColorScheme.light, events[1].color_scheme);
    try std.testing.expectEqual(Key{ .char = 'b' }, events[2].key.key);
}

test "a private report that is not the colour scheme is handed back whole" {
    const rejected = [_][]const u8{
        "\x1b[?997;0n", // no such scheme
        "\x1b[?997;3n", // no such scheme
        "\x1b[?997n", // no scheme
        "\x1b[?997;1;1n", // a field too many
        "\x1b[?996;1n", // a different report
        "\x1b[?6n", // the DECXCPR request
        "\x1b[?997:1;1n", // sub-parameters, which this report has none of
    };
    for (rejected) |bytes| {
        // Checked while the parser still holds it: an unhandled event
        // borrows from the parser's buffer.
        var storage: [KeyParser.min_buffer]u8 = undefined;
        var parser: KeyParser = .init(&storage);
        var events = parser.feed(bytes);
        const event = events.next().?;
        try std.testing.expectEqualStrings(bytes, event.unhandled);
        try std.testing.expect(events.next() == null);
    }
}

test "the plain colour scheme parser and the event agree" {
    for ([_][]const u8{ "\x1b[?997;1n", "\x1b[?997;2n" }) |bytes| {
        try std.testing.expectEqual(
            query.parseColorSchemeReply(bytes).?,
            one(bytes).?.color_scheme,
        );
    }
}

test "KeyEvent.matches binds across legacy, kitty, modifyOtherKeys and win32 encodings" {
    const cases = [_]struct { bytes: []const u8, on: Key, mods: Modifiers }{
        .{ .bytes = "\x18", .on = .{ .char = 'x' }, .mods = .{ .ctrl = true } },
        .{ .bytes = "\x1b[120;5u", .on = .{ .char = 'x' }, .mods = .{ .ctrl = true } },
        .{ .bytes = "\x1b[27;5;120~", .on = .{ .char = 'x' }, .mods = .{ .ctrl = true } },
        .{ .bytes = "\x1b[88;0;24;1;8;1_", .on = .{ .char = 'x' }, .mods = .{ .ctrl = true } },
        .{ .bytes = "?", .on = .{ .char = '?' }, .mods = .{} },
        .{ .bytes = "\x1b[47:63;2u", .on = .{ .char = '?' }, .mods = .{} },
        .{ .bytes = "\x1b[47;2;63u", .on = .{ .char = '?' }, .mods = .{} },
        .{ .bytes = "A", .on = .{ .char = 'a' }, .mods = .{ .shift = true } },
        .{ .bytes = "\x1b[97;2;65u", .on = .{ .char = 'a' }, .mods = .{ .shift = true } },
        .{ .bytes = "é", .on = .{ .char = 'é' }, .mods = .{} },
        .{ .bytes = "\x1b[1;5A", .on = .up, .mods = .{ .ctrl = true } },
        .{ .bytes = "\x1b[1;197A", .on = .up, .mods = .{ .ctrl = true } },
        .{ .bytes = "\x1b[120;197u", .on = .{ .char = 'x' }, .mods = .{ .ctrl = true } },
    };
    for (cases) |case| {
        var buffer: [256]u8 = undefined;
        var parser: KeyParser = .init(&buffer);
        var events = parser.feed(case.bytes);
        const ev = events.next().?.key;
        try std.testing.expect(ev.matches(case.on, case.mods));
        var locked = case.mods;
        locked.caps_lock = true;
        locked.num_lock = true;
        try std.testing.expect(ev.matches(case.on, locked));
        var wrong = case.mods;
        wrong.alt = !wrong.alt;
        try std.testing.expect(!ev.matches(case.on, wrong));
        try std.testing.expect(!ev.matches(.escape, case.mods));
        try std.testing.expect(events.next() == null);
    }
}

test "KeyEvent.matches leaves event kind to the caller and refuses typed clusters" {
    var ev: KeyEvent = .{ .key = .{ .char = 'a' }, .mods = .{ .num_lock = true, .caps_lock = true } };
    for ([_]Kind{ .press, .repeat, .release }) |kind| {
        ev.kind = kind;
        try std.testing.expect(ev.matches(.{ .char = 'a' }, .{}));
    }
    ev.text_buffer[0..3].* = "á".*;
    ev.text_len = 3;
    try std.testing.expect(!ev.matches(.{ .char = 'a' }, .{}));
    ev.text_buffer[0] = 0xff;
    ev.text_len = 1;
    try std.testing.expect(!ev.matches(.{ .char = 'a' }, .{}));
    var shifted: KeyEvent = .{ .key = .{ .char = '/' }, .shifted = '?', .mods = .{ .shift = true, .caps_lock = true } };
    try std.testing.expect(shifted.matches(.{ .char = '?' }, .{ .num_lock = true }));
    shifted.mods.shift = false;
    try std.testing.expect(!shifted.matches(.{ .char = '?' }, .{}));
}

test "Event.copy survives parser reuse for text, sequences and replies" {
    const cases = [_][]const u8{ "café 🐈", "\x1b]0;unknown\x07", "\x1b_Gi=9;OK\x1b\\", "\x1bP>|terminal\x1b\\" };
    for (cases) |bytes| {
        var buffer: [256]u8 = undefined;
        var parser: KeyParser = .init(&buffer);
        var events = parser.feed(bytes);
        const original = events.next().?;
        const storage = try std.testing.allocator.alloc(u8, original.copySize().raw());
        defer std.testing.allocator.free(storage);
        const kept = try original.copy(storage);
        const second = try std.testing.allocator.alloc(u8, kept.copySize().raw());
        defer std.testing.allocator.free(second);
        const expected = try kept.copy(second);
        var later = parser.feed("overwrite the borrowed bytes");
        _ = later.next();
        try std.testing.expectEqualDeep(expected, kept);
        if (kept == .reply and kept.reply == .graphics) try std.testing.expect(kept.reply.graphics.ok());
    }
    const key_event: Event = .{ .key = .{ .key = .{ .char = 'é' } } };
    try std.testing.expectEqual(@as(usize, 0), key_event.copySize().raw());
    try std.testing.expectEqualDeep(key_event, try key_event.copy(&.{}));
    var short = [_]u8{99};
    try std.testing.expectError(error.NoSpaceLeft, (Event{ .text = "long" }).copy(&short));
    try std.testing.expectEqual(@as(u8, 99), short[0]);
}

//=========================================================================
// The encoder against the decoder.
//
// `encodeKey` is the inverse of this parser: what it writes for a key, this
// reads back as that key. The corpus is every spelling of a key the tests
// above decode, generated across the modifiers, kinds, alternates and text
// each protocol carries.
//=========================================================================

/// Every key the parser reads off `bytes`, flushed, into `out`.
fn decodeKeys(bytes: []const u8, out: []KeyEvent) []KeyEvent {
    var storage: [256]u8 = undefined;
    var parser: KeyParser = .init(&storage);
    var n: usize = 0;
    var events = parser.feed(bytes);
    while (events.next()) |event| switch (event) {
        .key => |k| {
            if (n < out.len) out[n] = k;
            n += 1;
        },
        else => {},
    };
    if (parser.flush()) |event| switch (event) {
        .key => |k| {
            if (n < out.len) out[n] = k;
            n += 1;
        },
        else => {},
    };
    return out[0..@min(n, out.len)];
}

/// Writes every spelling of a key in the corpus to `visit`, one at a time.
fn keyCorpus(comptime visit: anytype, context: anytype) !void {
    var buffer: [96]u8 = undefined;
    const Print = struct {
        fn go(comptime fmt: []const u8, b: []u8, args: anytype) []const u8 {
            return std.mem.print(b, fmt, args) catch unreachable; // glint-ignore: Z026 -- the corpus uses a 96-byte buffer for bounded numeric key sequences
        }
    };

    // Plain bytes, alt as ESC in front of them, and text past ASCII.
    var byte: u8 = 0;
    while (byte < 0x80) : (byte += 1) {
        try visit(context, &.{byte});
        // Two escapes are two keys.
        if (byte != 0x1b) try visit(context, &.{ 0x1b, byte });
    }
    for ([_][]const u8{ "\u{e9}", "\u{4e2d}", "\u{1f642}", "\x1b\u{e9}", "\x1b\u{441}" }) |text| try visit(context, text);

    // The legacy cursor and function keys, in both introducers, bare and
    // with every legacy modifier parameter.
    const mods_params = [_]u16{ 2, 3, 4, 5, 6, 7, 8, 9, 10, 13, 16, 17, 33, 64 };
    for ("ABCDEFHPQS") |final| {
        try visit(context, Print.go("\x1b[{c}", &buffer, .{final}));
        try visit(context, Print.go("\x1bO{c}", &buffer, .{final}));
        for (mods_params) |m| {
            try visit(context, Print.go("\x1b[1;{d}{c}", &buffer, .{ m, final }));
            try visit(context, Print.go("\x1bO{d}{c}", &buffer, .{ m, final }));
        }
    }
    for ("RMXjklmnopqrstuvwxy") |final| {
        try visit(context, Print.go("\x1bO{c}", &buffer, .{final}));
        try visit(context, Print.go("\x1bO5{c}", &buffer, .{final}));
    }
    const numbers = [_]u16{ 1, 2, 3, 4, 5, 6, 7, 8, 11, 12, 13, 14, 15, 17, 18, 19, 20, 21, 23, 24, 25, 26, 28, 29, 31, 32, 33, 34, 42, 43, 44, 45, 46 };
    for (numbers) |n| {
        try visit(context, Print.go("\x1b[{d}~", &buffer, .{n}));
        for (mods_params) |m| try visit(context, Print.go("\x1b[{d};{d}~", &buffer, .{ n, m }));
    }
    for ([_][]const u8{
        "\x1b[Z",  "\x1b[1;5Z", "\x1b[2$", "\x1b[5^", "\x1b[3@", "\x1b[23$", "\x1b[11^", "\x1b[23@",
        "\x1b[a",  "\x1b[b",    "\x1b[c",  "\x1b[d",  "\x1bOa",  "\x1bOb",   "\x1bOc",   "\x1bOd",
        "\x1b[[A", "\x1b[[B",   "\x1b[[C", "\x1b[[D", "\x1b[[E",
    }) |bytes| try visit(context, bytes);

    // modifyOtherKeys.
    const mok_codes = [_]u21{ 9, 13, 27, 127, ' ', 'a', 'A', '1', '!', 'i', 'm', '[', 0xe9 };
    for (mok_codes) |code| for (mods_params) |m| {
        try visit(context, Print.go("\x1b[27;{d};{d}~", &buffer, .{ m, code }));
    };

    // Kitty: every named codepoint and a spread of characters, across the
    // modifiers, kinds, alternates and text the protocol carries.
    var codes: [128]u21 = undefined;
    var count: usize = 0;
    for ([_]u21{ 9, 13, 27, 127, ' ', 'a', 'z', '1', '/', 0xe9, 0x441, 0x1f642 }) |c| {
        codes[count] = c;
        count += 1;
    }
    var cp: u21 = 57358;
    while (cp <= 57454) : (cp += 1) if (protocolKey(cp) != null) {
        codes[count] = cp;
        count += 1;
    };
    const kitty_mods = [_]u16{ 1, 2, 3, 5, 6, 9, 17, 33, 65, 129, 256 };
    for (codes[0..count]) |code| {
        try visit(context, Print.go("\x1b[{d}u", &buffer, .{code}));
        for (kitty_mods) |m| for ([_]u8{ 1, 2, 3 }) |kind| {
            try visit(context, Print.go("\x1b[{d};{d}:{d}u", &buffer, .{ code, m, kind }));
        };
    }
    for ([_][]const u8{
        "\x1b[97:65;2u",                         "\x1b[97:65:97;2;65u", "\x1b[97::98u",          "\x1b[1089::99;5u",
        "\x1b[97;;97u",                          "\x1b[97;;97:98u",     "\x1b[233;;233u",        "\x1b[97;;128578u",
        "\x1b[97;2;65u",                         "\x1b[97;5:3u",        "\x1b[97:65:98;2:2;65u", "\x1b[49:33;2;33u",
        "\x1b[97;1:1u",                          "\x1b[13;2u",          "\x1b[2;5~",             "\x1b[3;1:3~",
        "\x1b[1;1:2A",                           "\x1b[1;129A",         "\x1b[1;5:3P",           "\x1b[13;65~",
        "\x1b[97;;128578:128578:128578:128578u",
    }) |bytes| try visit(context, bytes);
    try visit(context, "\x1b[2325;;2325:2381:2359:2381:2350u");

    // Win32 input mode.
    for (win32_named) |entry| try visit(context, entry.bytes);
    for ([_][]const u8{ "\x1b[65;30;97;1;0;1_", "\x1b[65;30;65;1;16;1_", "\x1b[65;30;1;1;8;1_", "\x1b[65;30;97;0;0;1_" }) |bytes| try visit(context, bytes);
}

const every_flag: key_encode.KeyEncoding = .{ .kitty = .fromBits(0b11111) };

const RoundTrip = struct {
    keys: usize = 0,

    fn visit(rt: *RoundTrip, bytes: []const u8) !void {
        var decoded: [4]KeyEvent = undefined;
        for (decodeKeys(bytes, &decoded)) |k| {
            rt.keys += 1;
            var buffer: [128]u8 = undefined;
            var w: std.Io.Writer = .fixed(&buffer);
            try key_encode.encodeKey(&w, k, every_flag);
            var again: [4]KeyEvent = undefined;
            const back = decodeKeys(w.buffered(), &again);
            std.testing.expectEqual(@as(usize, 1), back.len) catch |err| {
                std.log.err("{any} from {any} wrote {any}\n", .{ k, bytes, w.buffered() });
                return err;
            };
            std.testing.expectEqual(k, back[0]) catch |err| {
                std.log.err("{any} from {any} wrote {any}\n", .{ k, bytes, w.buffered() });
                return err;
            };
        }
    }
};

test "every key the parser reads, encoded with every kitty flag, reads back as itself" {
    var rt: RoundTrip = .{};
    try keyCorpus(RoundTrip.visit, &rt);
    // The corpus is what it says it is, not a handful of cases.
    try std.testing.expect(rt.keys > 2000);
}

/// What one encoding writes for a key, and whether that is a projection:
/// the key it reads back as is written the same way again.
const Projection = struct {
    enc: key_encode.KeyEncoding,
    single: usize = 0,

    fn visit(pr: *Projection, bytes: []const u8) !void {
        var decoded: [4]KeyEvent = undefined;
        for (decodeKeys(bytes, &decoded)) |k| {
            var first: [128]u8 = undefined;
            var w: std.Io.Writer = .fixed(&first);
            try key_encode.encodeKey(&w, k, pr.enc);
            if (w.buffered().len == 0) continue;
            var again: [4]KeyEvent = undefined;
            const back = decodeKeys(w.buffered(), &again);
            // Two keys from one: alt and escape written as two escapes, or
            // text of several codepoints, which reads back as text.
            if (back.len != 1) continue;
            pr.single += 1;
            var second: [128]u8 = undefined;
            var w2: std.Io.Writer = .fixed(&second);
            try key_encode.encodeKey(&w2, back[0], pr.enc);
            std.testing.expectEqualStrings(w.buffered(), w2.buffered()) catch |err| {
                std.log.err("{any}: {any} -> {any} -> {any}\n", .{ pr.enc, k, w.buffered(), back[0] });
                return err;
            };
        }
    }
};

test "every encoding writes a key that reads back as a key it writes the same way" {
    // The decoder reads BS as control and backspace, so DECBKM is the one
    // state it cannot read back and is left out here.
    var state: u8 = 0;
    while (state < 8) : (state += 1) {
        var pr: Projection = .{ .enc = .{
            .modify_other_keys = state & 1 != 0,
            .cursor_keys_application = state & 2 != 0,
            .keypad_application = state & 4 != 0,
        } };
        try keyCorpus(Projection.visit, &pr);
        try std.testing.expect(pr.single > 1000);
    }
    // Kitty's flags without disambiguation or every key as a sequence keep
    // control and a letter as its control code, which is tab or enter or
    // escape as well; those are kitty's own ambiguity and are left out.
    var bits: u8 = 1;
    while (bits < 32) : (bits += 1) {
        if (bits & 0b1001 == 0) continue;
        var pr: Projection = .{ .enc = .{ .kitty = .fromBits(@intCast(bits)) } };
        try keyCorpus(Projection.visit, &pr);
        try std.testing.expect(pr.single > 1000);
    }
}

test "legacy spellings a terminal sends read back exactly through the legacy encoder" {
    const cases = [_]struct { bytes: []const u8, enc: key_encode.KeyEncoding = .{} }{
        .{ .bytes = "a" },                                                    .{ .bytes = "A" },                                                   .{ .bytes = "\x01" },
        .{ .bytes = "\x1ba" },                                                .{ .bytes = "\x1b\x01" },                                            .{ .bytes = "\x00" },
        .{ .bytes = "\x7f" },                                                 .{ .bytes = "\x08" },                                                .{ .bytes = "\r" },
        .{ .bytes = "\t" },                                                   .{ .bytes = "\x1b[Z" },                                              .{ .bytes = "\x1b\t" },
        .{ .bytes = "\x1b[A" },                                               .{ .bytes = "\x1b[1;5C" },                                           .{ .bytes = "\x1bOA", .enc = .{ .cursor_keys_application = true } },
        .{ .bytes = "\x1bOP" },                                               .{ .bytes = "\x1b[1;2Q" },                                           .{ .bytes = "\x1b[13;5~" },
        .{ .bytes = "\x1b[15~" },                                             .{ .bytes = "\x1b[34;3~" },                                          .{ .bytes = "\x1b[42~" },
        .{ .bytes = "\x1b[3~" },                                              .{ .bytes = "\x1b[6;2~" },                                           .{ .bytes = "\x1b[E" },
        .{ .bytes = "\x1bOp", .enc = .{ .keypad_application = true } },       .{ .bytes = "\x1bO5k", .enc = .{ .keypad_application = true } },     .{ .bytes = "\x1b[27;5;13~" },
        .{ .bytes = "\x1b[27;2;27~" },                                        .{ .bytes = "\x1b[105;5u" },                                         .{ .bytes = "\x1b[97;6u" },
        .{ .bytes = "\x1b[33;5u" },                                           .{ .bytes = "\x1b\u{e9}" },                                          .{ .bytes = "\x1b[27;5;97~", .enc = .{ .modify_other_keys = true } },
        .{ .bytes = "\x1b[27;2;65~", .enc = .{ .modify_other_keys = true } }, .{ .bytes = "\x1b[27;2;9~", .enc = .{ .modify_other_keys = true } },
    };
    for (cases) |case| {
        var decoded: [4]KeyEvent = undefined;
        const k = decodeKeys(case.bytes, &decoded);
        try std.testing.expectEqual(@as(usize, 1), k.len);
        var buffer: [64]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buffer);
        try key_encode.encodeKey(&w, k[0], case.enc);
        try std.testing.expectEqualStrings(case.bytes, w.buffered());
    }
}

test "fuzz the encoder against the parser" {
    // The property: every key the parser reads off any input, written with
    // every kitty flag, reads back as itself -- less the alternates the
    // protocol does not carry, a shifted form without shift held and either
    // alternate on a key that is not a codepoint, and less a typed
    // codepoint in the block the protocol gives to its named keys and
    // reserves the rest of: written as `CSI u` it reads back as a named key
    // or as nothing, and the text it came as is the only way to say it.
    const fuzz = @import("shakedown");
    const examples = [_][]const u8{
        "\x1b[97:65:98;2:3;65u",
        "\x1b[1;129A\x1b[3;5:2~",
        "a\x01\x1bb\x1b[27;6;97~",
        "\x1b[57399:65;2;48u\x1b[1u",
    };
    const property = struct {
        fn holds(bytes: []const u8) !void {
            var decoded: [64]KeyEvent = undefined;
            for (decodeKeys(bytes, &decoded)) |k| {
                switch (k.key) {
                    .char => |cp| if (cp >= 57344 and cp <= 57599) continue,
                    else => {},
                }
                var expected = k;
                if (!k.mods.shift) expected.shifted = null;
                if (k.key != .char) {
                    expected.shifted = null;
                    expected.base = null;
                }
                var buffer: [160]u8 = undefined;
                var w: std.Io.Writer = .fixed(&buffer);
                try key_encode.encodeKey(&w, k, every_flag);
                var again: [4]KeyEvent = undefined;
                const back = decodeKeys(w.buffered(), &again);
                try std.testing.expectEqual(@as(usize, 1), back.len);
                try std.testing.expectEqual(expected, back[0]);
            }
        }

        fn body(_: void, case: *fuzz.Case) !void {
            var input: [256]u8 = undefined;
            try holds(fuzz.gen.mutated(case.source, &input, &examples));
        }
    };
    for (examples) |example| try property.holds(example);
    try fuzz.check(std.testing.allocator, {}, property.body, .{});
}
