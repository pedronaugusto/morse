//! The Windows console keyboard, in the two shapes it reaches a program.
//!
//! A console gives a program keys twice over. A terminal that has been put
//! into win32 input mode (DEC private mode 9001) sends every key as
//! `CSI Vk ; Sc ; Uc ; Kd ; Cs ; Rc _`, which is ordinary input on the
//! ordinary byte stream and is decoded by `KeyParser` like everything else.
//! A program that reads the console directly instead gets `INPUT_RECORD`
//! structures, which are not bytes at all.
//!
//! Both carry the same fields, so both are read through one table here: a
//! virtual-key code, a UTF-16 code unit, and the control-key state.
//!
//! Nothing in this file calls or imports an operating system API. The record
//! types are declared here, field for field, so that the translation compiles
//! and is tested on every platform; a caller reads the real records with
//! whichever API it likes and copies the fields across.
//!
//! What this file will never hold: a console handle. It opens nothing, reads
//! nothing and sets no console mode; `win32Input` writes the sequence that
//! asks for the other shape, and the rest is the caller's.

const std = @import("std");
const aegis = @import("aegis");
const key = @import("key/event.zig");
const mouse = @import("mouse.zig");

const KeyEvent = key.KeyEvent;
const Modifiers = key.Modifiers;
const MouseEvent = mouse.MouseEvent;
const Resize = key.Resize;

//=========================================================================
// The control-key state.
//=========================================================================

/// The bits of `dwControlKeyState`, which both shapes carry unchanged.
pub const ControlKeyState = struct {
    /// The right alt key is down. AltGr sets this and both control bits.
    pub const right_alt: u32 = 0x0001;
    /// The left alt key is down.
    pub const left_alt: u32 = 0x0002;
    /// The right control key is down.
    pub const right_ctrl: u32 = 0x0004;
    /// The left control key is down.
    pub const left_ctrl: u32 = 0x0008;
    /// Either shift key is down. The console does not say which.
    pub const shift: u32 = 0x0010;
    /// Num lock is on.
    pub const num_lock: u32 = 0x0020;
    /// Scroll lock is on.
    pub const scroll_lock: u32 = 0x0040;
    /// Caps lock is on.
    pub const caps_lock: u32 = 0x0080;
    /// The key is one of the duplicated navigation or keypad keys.
    pub const enhanced: u32 = 0x0100;
};

/// The modifiers a `dwControlKeyState` stands for.
///
/// Left and right collapse into one flag each, because that is what
/// `Modifiers` says and what every other protocol here reports. The lock
/// states come across as the lock fields, which is where the kitty protocol
/// puts them too. Nothing in this encoding can say super, hyper or meta: the
/// Windows key reaches a console as a key of its own, never as a state.
fn modifiers(state: u32) Modifiers {
    return .{
        .shift = state & ControlKeyState.shift != 0,
        .alt = state & (ControlKeyState.left_alt | ControlKeyState.right_alt) != 0,
        .ctrl = state & (ControlKeyState.left_ctrl | ControlKeyState.right_ctrl) != 0,
        .caps_lock = state & ControlKeyState.caps_lock != 0,
        .num_lock = state & ControlKeyState.num_lock != 0,
    };
}

/// Right Alt and a control bit compose printable text on AltGr layouts.
/// Apply the same rule after pairing UTF-16 halves as for a single unit.
fn characterModifiers(state: u32, cp: u21) Modifiers {
    var mods = modifiers(state);
    if (state & ControlKeyState.right_alt != 0 and mods.ctrl and
        cp >= 0x20 and cp != 0x7f)
    {
        mods.alt = false;
        mods.ctrl = false;
    }
    return mods;
}

//=========================================================================
// The virtual-key table.
//=========================================================================

/// The key a virtual-key code names, or null when it names none.
///
/// Only the keys that have a name in `key.Key`. The letters, digits and
/// punctuation are deliberately absent: what those keys produced is in the
/// character field, which the layout has already been applied to, and a table
/// here would be a second opinion about a US keyboard.
fn keyFromVirtualKey(vk: u16) ?key.Key {
    return switch (vk) {
        0x08 => .backspace,
        0x09 => .tab,
        0x0c => .kp_begin, // VK_CLEAR, which is keypad 5 with num lock off
        0x0d => .enter,
        0x13 => .pause,
        0x14 => .caps_lock,
        0x1b => .escape,
        0x20 => .{ .char = ' ' },
        0x21 => .page_up,
        0x22 => .page_down,
        0x23 => .end,
        0x24 => .home,
        0x25 => .left,
        0x26 => .up,
        0x27 => .right,
        0x28 => .down,
        0x2c => .print_screen,
        0x2d => .insert,
        0x2e => .delete,
        0x5b => .left_super,
        0x5c => .right_super,
        0x5d => .menu,
        0x60 => .kp_0,
        0x61 => .kp_1,
        0x62 => .kp_2,
        0x63 => .kp_3,
        0x64 => .kp_4,
        0x65 => .kp_5,
        0x66 => .kp_6,
        0x67 => .kp_7,
        0x68 => .kp_8,
        0x69 => .kp_9,
        0x6a => .kp_multiply,
        0x6b => .kp_add,
        0x6c => .kp_separator,
        0x6d => .kp_subtract,
        0x6e => .kp_decimal,
        0x6f => .kp_divide,
        // VK_F1 through VK_F24, which is further than any other protocol here
        // reaches and still fits the `f` field.
        0x70...0x87 => .{ .f = @intCast(vk - 0x70 + 1) },
        0x90 => .num_lock,
        0x91 => .scroll_lock,
        // The sided modifier keys. `VK_SHIFT`, `VK_CONTROL` and `VK_MENU` are
        // the unsided codes a console sends, and alone they come out as the
        // left key, which is the one every keyboard has; a record's enhanced
        // bit says right for Ctrl and Alt (`keyFromFields`).
        0x10, 0xa0 => .left_shift,
        0x11, 0xa2 => .left_ctrl,
        0x12, 0xa4 => .left_alt,
        0xa1 => .right_shift,
        0xa3 => .right_ctrl,
        0xa5 => .right_alt,
        0xad => .mute_volume,
        0xae => .lower_volume,
        0xaf => .raise_volume,
        0xb0 => .media_track_next,
        0xb1 => .media_track_previous,
        0xb2 => .media_stop,
        0xb3 => .media_play_pause,
        else => null,
    };
}

/// The key a console key event stands for, with `mods` updated for a control
/// the character field folded a modifier into.
///
/// The character field wins when it holds one, because the layout has already
/// been applied to it: `shift` and `a` arrives as `A`, exactly as it would in
/// a byte stream, and comes out the same key the plain-text path gives. The
/// virtual key is what names a key that produced no character at all — an
/// arrow, a function key, shift held on its own.
///
/// A control code in the character field means the console folded control
/// into it. The virtual key names the key when it can; failing that, a letter
/// or digit virtual key is that letter, so control and `A` is `a` with
/// `Modifiers.ctrl`; failing that, the control code is read the way the
/// legacy path reads the same byte.
///
/// Returns null for a key that stands for nothing — no character, no name.
/// The surrogate halves never reach here: `State.decode` pairs them
/// first, because neither half is a codepoint on its own.
fn keyFromFields(vk: u16, uc: u16, enhanced: bool, mods: *Modifiers) ?key.Key {
    if (uc >= 0x20 and uc != 0x7f) return .{ .char = uc };
    // The unsided Ctrl and Alt: the enhanced bit is the right-hand key, as
    // the AltGr reading below already takes it. Shift has no enhanced one.
    if (enhanced and vk == 0x11) return .right_ctrl;
    if (enhanced and vk == 0x12) return .right_alt;
    if (keyFromVirtualKey(vk)) |named| return named;
    if (vk >= '0' and vk <= '9') return .{ .char = @intCast(vk) };
    if (vk >= 'A' and vk <= 'Z') return .{ .char = @as(u21, @intCast(vk)) + ('a' - 'A') };
    if (uc != 0) return key.asciiKey(@intCast(uc), mods);
    return null;
}

/// The high half of a UTF-16 surrogate pair.
fn isHighSurrogate(unit: u16) bool {
    return unit >= 0xd800 and unit <= 0xdbff;
}

/// The low half of a UTF-16 surrogate pair.
fn isLowSurrogate(unit: u16) bool {
    return unit >= 0xdc00 and unit <= 0xdfff;
}

/// A virtual key that is one of the Alt keys.
fn isAltKey(vk: u16) bool {
    return vk == 0x12 or vk == 0xa4 or vk == 0xa5;
}

/// What one console key record turned out to be.
pub const Key = union(enum) {
    /// A key.
    key: KeyEvent,
    /// The record was understood and produced no key yet: half a surrogate
    /// pair waiting for the other half, or a keypad digit being composed
    /// into a character with Alt held.
    held,
    /// Not a key this package can name.
    unknown,
};

/// What a console keyboard has to remember between records.
///
/// A console sends a character outside the basic multilingual plane as two
/// records, each carrying half a UTF-16 surrogate pair. Neither half is a
/// codepoint, so neither is a key; held together they are one. And a keypad
/// digit typed into an Alt composition is not a key going down, so its
/// coming up is not one either.
///
/// `KeyParser` keeps one of these for the sequences mode 9001 sends, and
/// `Decoder` keeps one for the records a program reads itself. Both
/// shapes carry the same fields and both need the same memory.
pub const State = struct {
    /// The high half of a surrogate pair, waiting for its low half. Dropped
    /// the moment anything else arrives, because a pair that is not
    /// consecutive is not a pair.
    high_surrogate: ?u16 = null,
    /// Whether the pending high half arrived as a character composed on an
    /// Alt key-up record and must therefore become a press when completed.
    high_surrogate_is_alt_composed: bool = false,
    /// The keypad digits that went down as part of an Alt composition and
    /// have not come up, one bit a digit from 0.
    composing_digits: u10 = 0,

    /// Forgets a half-arrived character and the digits of a composition.
    /// What a program calls when the console has been reset underneath it.
    pub fn reset(st: *State) void {
        st.* = .{};
    }

    /// One key event, from either shape, as a `KeyEvent`.
    ///
    /// `down` chooses `Kind.press` or `Kind.release`. The text is set from
    /// the character field on the same terms as the rest of the package:
    /// what the terminal said the key produced, and nothing when a modifier
    /// other than shift means the key produced a control code rather than
    /// text.
    ///
    /// Three things a console does that no other keyboard protocol does are
    /// handled here. A character outside the basic plane arrives as two
    /// records and is paired. A character composed by holding Alt and typing
    /// digits on the keypad arrives on the Alt key **coming up**, with the
    /// keypad digits themselves carrying nothing, so those are held and the
    /// character is reported as a press; a control code composed that way is
    /// the key it is everywhere else, 13 being enter. A digit held that way
    /// is held as it comes up too, before the Alt key or after it, and the
    /// character stands for the Alt key's release, which has no event of its
    /// own: a program that tracks held keys takes Alt as up when a character
    /// comes without `Modifiers.alt`. And AltGr sets the right-Alt bit and a
    /// control bit together, which is indistinguishable from control and alt
    /// except that it also produced a character — so a record with right
    /// Alt, a control bit and a character of its own is reported as the
    /// character, with neither modifier.
    pub fn decode(st: *State, vk: u16, uc: u16, control_key_state: u32, down: bool) Key {
        const alt_down = control_key_state &
            (ControlKeyState.left_alt | ControlKeyState.right_alt) != 0;
        const ctrl_down = control_key_state &
            (ControlKeyState.left_ctrl | ControlKeyState.right_ctrl) != 0;

        // The composed character, on the way up. It has to be read before
        // the key-up half is dropped, which is the reason it was missed:
        // nothing else a program wants arrives on a key release.
        if (!down and isAltKey(vk) and uc != 0 and !isHighSurrogate(uc) and !isLowSurrogate(uc)) {
            st.high_surrogate = null;
            st.high_surrogate_is_alt_composed = false;
            var ev: KeyEvent = .{ .key = .{ .char = uc }, .kind = .press };
            if (uc < 0x20 or uc == 0x7f) {
                ev.key = key.asciiKey(@intCast(uc), &ev.mods);
                return .{ .key = ev };
            }
            var utf8: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(@intCast(uc), &utf8) catch 0;
            if (n != 0) key.setText(&ev, utf8[0..n]);
            return .{ .key = ev };
        }

        // A keypad digit with Alt held and nothing else is one digit of that
        // composition, not a keypress of its own. Alt and nothing else:
        // control or shift alongside it makes a chord, which is reported.
        // The digit coming up belongs to whatever it went down as.
        if (vk >= 0x60 and vk <= 0x69) {
            const digit = @as(u10, 1) << @intCast(vk - 0x60);
            const shift_down = control_key_state & ControlKeyState.shift != 0;
            const composing = if (down)
                alt_down and !ctrl_down and !shift_down and uc == 0
            else
                st.composing_digits & digit != 0;
            st.composing_digits &= ~digit;
            if (composing) {
                if (down) st.composing_digits |= digit;
                return .held;
            }
        }

        var unit = uc;
        if (isHighSurrogate(unit)) {
            st.high_surrogate = unit;
            st.high_surrogate_is_alt_composed = !down and isAltKey(vk);
            return .held;
        }
        if (isLowSurrogate(unit)) {
            const high = st.high_surrogate orelse {
                st.high_surrogate_is_alt_composed = false;
                return .held;
            };
            const alt_composed = st.high_surrogate_is_alt_composed;
            st.high_surrogate = null;
            st.high_surrogate_is_alt_composed = false;
            const cp = 0x10000 +
                ((@as(u21, high) - 0xd800) << 10) +
                (@as(u21, unit) - 0xdc00);
            var ev: KeyEvent = .{
                .key = .{ .char = cp },
                .mods = if (alt_composed) .{} else characterModifiers(control_key_state, cp),
                .kind = if (alt_composed or down) .press else .release,
            };
            var utf8: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(cp, &utf8) catch 0;
            if (n != 0) key.setText(&ev, utf8[0..n]);
            return .{ .key = ev };
        }
        // Anything that is not a low surrogate ends a pair that never
        // finished.
        st.high_surrogate = null;
        st.high_surrogate_is_alt_composed = false;

        var mods = characterModifiers(control_key_state, unit);

        const which = keyFromFields(vk, unit, control_key_state & ControlKeyState.enhanced != 0, &mods) orelse return .unknown;
        unit = uc;

        var ev: KeyEvent = .{
            .key = which,
            .mods = mods,
            .kind = if (down) .press else .release,
        };
        if (unit >= 0x20 and unit != 0x7f) {
            var utf8: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(@intCast(unit), &utf8) catch 0;
            if (n != 0) key.setText(&ev, utf8[0..n]);
        }
        return .{ .key = ev };
    }
};

//=========================================================================
// Console input records.
//=========================================================================

/// A `KEY_EVENT_RECORD`, field for field.
///
/// Declared here rather than imported so that this translation compiles and
/// is tested everywhere. A caller reads the real record with the API of its
/// choice and copies the fields across; the names are the record's own.
pub const KeyRecord = struct {
    /// `bKeyDown`. False is the key coming up.
    key_down: bool = false,
    /// `wRepeatCount`. How many times the key press this record stands for
    /// happened; auto-repeat is what makes it more than one.
    repeat_count: u16 = 1,
    /// `wVirtualKeyCode`.
    virtual_key_code: u16 = 0,
    /// `wVirtualScanCode`. Carried for completeness; nothing here reads it,
    /// because it names a position on a keyboard rather than a key.
    virtual_scan_code: u16 = 0,
    /// `uChar.UnicodeChar`, one UTF-16 code unit.
    unicode_char: u16 = 0,
    /// `dwControlKeyState`.
    control_key_state: u32 = 0,
};

/// A `MOUSE_EVENT_RECORD`, field for field.
pub const MouseRecord = struct {
    /// `dwMousePosition.X`, a column counted from zero.
    x: u16 = 0,
    /// `dwMousePosition.Y`, a row counted from zero.
    y: u16 = 0,
    /// `dwButtonState`. The low word is which buttons are down; the high word
    /// is a signed wheel distance when `event_flags` says the wheel moved.
    button_state: u32 = 0,
    /// `dwControlKeyState`, the same bits a key record carries.
    control_key_state: u32 = 0,
    /// `dwEventFlags`.
    event_flags: u32 = 0,

    /// `dwButtonState`: the leftmost button.
    pub const button_1: u32 = 0x0001;
    /// `dwButtonState`: the rightmost button.
    pub const button_2: u32 = 0x0002;
    /// `dwButtonState`: the second button from the left, usually the middle.
    pub const button_3: u32 = 0x0004;
    /// `dwButtonState`: the third button from the left.
    pub const button_4: u32 = 0x0008;
    /// `dwButtonState`: the fourth button from the left.
    pub const button_5: u32 = 0x0010;

    /// `dwEventFlags`: the pointer moved.
    pub const moved: u32 = 0x0001;
    /// `dwEventFlags`: the second click of a double click.
    pub const double_click: u32 = 0x0002;
    /// `dwEventFlags`: the vertical wheel turned.
    pub const wheeled: u32 = 0x0004;
    /// `dwEventFlags`: the horizontal wheel turned.
    pub const hwheeled: u32 = 0x0008;
};

/// A `WINDOW_BUFFER_SIZE_RECORD`: the new size of the screen buffer, in
/// characters.
pub const SizeRecord = struct {
    /// `dwSize.X`.
    cols: u16 = 0,
    /// `dwSize.Y`.
    rows: u16 = 0,
};

/// One `INPUT_RECORD`, as the union its `EventType` selects.
pub const Record = union(enum) {
    /// `KEY_EVENT`.
    key: KeyRecord,
    /// `MOUSE_EVENT`.
    mouse: MouseRecord,
    /// `WINDOW_BUFFER_SIZE_EVENT`.
    window_buffer_size: SizeRecord,
    /// `MENU_EVENT` and `FOCUS_EVENT`, which Windows documents as internal
    /// and a program is told to ignore.
    other,
};

/// What a console record turned out to be.
///
/// Three of the things `morse` already models. It is not `key.Event`, because
/// a console reports the mouse as a record rather than as a sequence the key
/// parser has to hand back undecoded.
pub const Event = union(enum) {
    /// A key went down or came up.
    key: KeyEvent,
    /// The mouse moved, or a button or wheel did.
    mouse: MouseEvent,
    /// The screen buffer changed size.
    resize: Resize,
};

/// The events one console record stands for, in order: none, one or two.
///
/// Two when a left-Ctrl press the decoder was holding in case it was half of
/// AltGr turns out not to be: the Ctrl press comes out first, then whatever
/// the record that settled it stands for. Take every event before the next
/// `Decoder.feed`; the iterator is a value and owns them.
pub const Events = struct {
    /// The events, of which the first `len` are set. Read them with `next`.
    events: [2]Event = undefined,
    /// How many there are.
    len: u2 = 0,
    /// How many `next` has handed back.
    index: u2 = 0,

    /// The next event of this record, or null when there are no more.
    pub fn next(it: *Events) ?Event {
        if (it.index == it.len) return null;
        defer it.index += 1;
        return it.events[it.index];
    }

    fn push(it: *Events, event: Event) void {
        it.events[it.len] = event;
        it.len += 1;
    }
};

/// Console input records turned into events.
///
/// It keeps the little state a console keyboard needs (see `State`), which
/// is why it is a value and not a function: a character outside the
/// basic plane and a character composed with Alt and the keypad each arrive
/// as more than one record, and nothing can pair them without remembering
/// the first.
///
/// No allocation, no call into an operating system, and no console handle.
/// Read the records with `ReadConsoleInputW` or whatever wrapper you prefer,
/// copy each one into a `Record`, and hand it to `feed`.
pub const Decoder = struct {
    /// How long a caller holds a possible synthetic Ctrl press before
    /// settling it with `flush`.
    ///
    /// Microsoft's current terminal input source says an AltGr keyboard
    /// generates a fake left-Ctrl press and a right-Alt press, and treats the
    /// Ctrl as genuine only when they are more than 50 ms apart:
    /// https://github.com/microsoft/terminal/blob/main/src/terminal/input/terminalInput.cpp#L363-L375
    pub const altgr_window: std.Io.Duration = aegis.units.Duration(.millisecond, u32).fromRaw(50).toIoDuration();

    /// What a half-arrived character is held in.
    state: State = .{},
    /// The buttons held after the last mouse record, so a record can name
    /// the button that changed while another remains down.
    mouse_buttons: u16 = 0,
    /// Report the key coming up as well as going down. The console reports
    /// both, and a program that wants only what was typed wants only the
    /// downs.
    ///
    /// The character composed with Alt and the keypad is reported either
    /// way: it rides a key-up record, but what it is is a keypress, so it
    /// comes out as one, and no release of the Alt key comes with it. The
    /// digits it was typed with are reported neither down nor up.
    report_key_up: bool = false,
    /// A left-Ctrl press held for `altgr_window` in case the right-Alt
    /// half of AltGr follows it. Another key, mouse or size record settles
    /// it as a Ctrl press, reported before that record's own event. Menu and
    /// focus records (`Record.other`) leave it held.
    pending_altgr_ctrl: ?KeyEvent = null,
    /// The synthetic modifier pair has arrived, and the records of its two
    /// keys -- left Ctrl and right Alt, repeats and releases -- are hidden
    /// until a record says neither is held. Every other key is reported.
    altgr_active: bool = false,

    /// Forgets half-arrived keyboard and mouse state. What a program calls
    /// after the console has been reset underneath it.
    pub fn reset(d: *Decoder) void {
        d.state.reset();
        d.mouse_buttons = 0;
        d.pending_altgr_ctrl = null;
        d.altgr_active = false;
    }

    /// Settles a left-Ctrl press that no right-Alt press followed within
    /// `altgr_window`.
    ///
    /// The decoder does no I/O and owns no clock. A caller that wants
    /// standalone modifier events calls this when its own timer expires,
    /// just as `KeyParser.flush` settles a lone Escape byte.
    pub fn flush(d: *Decoder) ?Event {
        const ev = d.pending_altgr_ctrl orelse return null;
        d.pending_altgr_ctrl = null;
        return .{ .key = ev };
    }

    /// The events one record stands for, in the order they happened.
    ///
    /// None for a record that stands for nothing a program acts on: a menu
    /// or focus record, a key event that names no key, half of a character
    /// still waiting for the rest of itself, and the key coming up unless
    /// `report_key_up` is set. Two when the record settles a held left-Ctrl
    /// press as a Ctrl press (see `Events`).
    ///
    /// `repeat_count` is not expanded here. One record can stand for several
    /// keypresses, and the field is on the record for a caller to read.
    pub fn feed(d: *Decoder, record: Record) Events {
        var out: Events = .{};
        switch (record) {
            .key => |r| {
                if (d.pending_altgr_ctrl) |pending| {
                    d.pending_altgr_ctrl = null;
                    if (isAltGrRightAltPress(r)) {
                        d.altgr_active = true;
                        return out;
                    }
                    // Not AltGr, so the Ctrl press was one. It happened
                    // before this record, and this record is read on the
                    // same terms as any other -- another Ctrl press is held
                    // in its turn.
                    out.push(.{ .key = pending });
                }
                if (d.keyEvent(r)) |event| out.push(event);
            },
            .mouse => |r| {
                // A mouse record is never half of AltGr either.
                if (d.flush()) |pending| out.push(pending);
                const ev = mouseEvent(r, d.mouse_buttons);
                d.mouse_buttons = @truncate(r.button_state);
                out.push(.{ .mouse = ev });
            },
            .window_buffer_size => |r| {
                if (d.flush()) |pending| out.push(pending);
                out.push(.{ .resize = .{ .rows = r.rows, .cols = r.cols } });
            },
            .other => {},
        }
        return out;
    }

    /// A key record read with no Ctrl press held.
    fn keyEvent(d: *Decoder, r: KeyRecord) ?Event {
        if (isPossibleAltGrCtrlPress(r)) {
            const event = d.decodeKey(r) orelse return null;
            d.pending_altgr_ctrl = event.key;
            return null;
        }

        if (d.altgr_active) {
            const held = r.control_key_state &
                (ControlKeyState.left_ctrl | ControlKeyState.right_alt) != 0;
            // A record that says neither key is held ends AltGr, whether or
            // not it is one of its keys: the releases can be lost, to a
            // window that lost focus while AltGr was down.
            if (!held) d.altgr_active = false;
            if (isAltGrKeyRecord(r)) return null;
        }

        return d.decodeKey(r);
    }

    fn decodeKey(d: *Decoder, r: KeyRecord) ?Event {
        const ev = switch (d.state.decode(
            r.virtual_key_code,
            r.unicode_char,
            r.control_key_state,
            r.key_down,
        )) {
            .key => |ev| ev,
            .held, .unknown => return null,
        };
        if (ev.kind == .release and !d.report_key_up) return null;
        return .{ .key = ev };
    }
};

fn isPossibleAltGrCtrlPress(r: KeyRecord) bool {
    const left_ctrl_key = r.virtual_key_code == 0xa2 or
        (r.virtual_key_code == 0x11 and r.control_key_state & ControlKeyState.enhanced == 0);
    return r.key_down and r.unicode_char == 0 and left_ctrl_key and
        r.control_key_state & ControlKeyState.left_ctrl != 0 and
        r.control_key_state & (ControlKeyState.right_ctrl |
            ControlKeyState.left_alt | ControlKeyState.right_alt) == 0;
}

fn isAltGrRightAltPress(r: KeyRecord) bool {
    const right_alt_key = r.virtual_key_code == 0xa5 or
        (r.virtual_key_code == 0x12 and r.control_key_state & ControlKeyState.enhanced != 0);
    return r.key_down and r.unicode_char == 0 and right_alt_key and
        r.control_key_state & ControlKeyState.left_ctrl != 0 and
        r.control_key_state & ControlKeyState.right_alt != 0;
}

/// A record of one of AltGr's own two keys, left Ctrl or right Alt, going
/// either way. By side: the unsided `VK_CONTROL` and `VK_MENU` are the left
/// Ctrl without the enhanced bit and the right Alt with it, so right Ctrl and
/// left Alt, pressed while AltGr is held, are keys of their own.
fn isAltGrKeyRecord(r: KeyRecord) bool {
    const enhanced = r.control_key_state & ControlKeyState.enhanced != 0;
    const left_ctrl_key = r.virtual_key_code == 0xa2 or
        (r.virtual_key_code == 0x11 and !enhanced);
    const right_alt_key = r.virtual_key_code == 0xa5 or
        (r.virtual_key_code == 0x12 and enhanced);
    return r.unicode_char == 0 and (left_ctrl_key or right_alt_key);
}

/// The mouse report a `MOUSE_EVENT_RECORD` stands for.
///
/// Coordinates come across counted from one, which is where every other mouse
/// report in this package counts from; a console counts from zero. Cells, not
/// pixels: a console has no pixels.
fn mouseEvent(r: MouseRecord, previous_buttons: u16) MouseEvent {
    // The wheel distance is a signed count in the high word, positive away
    // from the user and to the right.
    const distance: i16 = @bitCast(@as(u16, @truncate(r.button_state >> 16)));
    const mods = modifiers(r.control_key_state);

    var ev: MouseEvent = .{
        .button = .none,
        .x = @as(u32, r.x) + 1,
        .y = @as(u32, r.y) + 1,
        .press = false,
        .motion = r.event_flags & MouseRecord.moved != 0,
        .shift = mods.shift,
        .alt = mods.alt,
        .ctrl = mods.ctrl,
    };

    if (r.event_flags & MouseRecord.wheeled != 0) {
        ev.button = if (distance < 0) .wheel_down else .wheel_up;
        ev.press = true;
        return ev;
    }
    if (r.event_flags & MouseRecord.hwheeled != 0) {
        ev.button = if (distance < 0) .wheel_left else .wheel_right;
        ev.press = true;
        return ev;
    }

    const buttons: u16 = @truncate(r.button_state);
    const changed = buttons ^ previous_buttons;
    // A button record names the bit that changed, not merely the lowest bit
    // still down, and the second press of a double click is a button record.
    // Motion describes the buttons that are held instead.
    const reported = if (r.event_flags & MouseRecord.moved == 0 and changed != 0) changed else buttons;
    if (reported & MouseRecord.button_1 != 0) {
        ev.button = .left;
    } else if (reported & MouseRecord.button_3 != 0) {
        ev.button = .middle;
    } else if (reported & MouseRecord.button_2 != 0) {
        ev.button = .right;
    } else if (reported & MouseRecord.button_4 != 0) {
        ev.button = .button_8;
    } else if (reported & MouseRecord.button_5 != 0) {
        ev.button = .button_9;
    }
    // A pointer that moved with no button held is no release.
    ev.press = ev.motion or reported & buttons != 0;
    return ev;
}

/// One record through a decoder of its own, for a test about a single
/// record. A character that takes two records needs a decoder that lives
/// across both, and those tests make one. A decoder that has held nothing
/// has nothing to settle, so one record is at most one event.
fn oneRecord(record: Record, key_up: bool) ?Event {
    var decoder: Decoder = .{ .report_key_up = key_up };
    return single(&decoder, record);
}

/// The event one record stands for, for a test in which no record stands for
/// two. One that does is a failure of the test, not of the decoder.
fn single(decoder: *Decoder, record: Record) ?Event {
    var events = decoder.feed(record);
    const event = events.next() orelse return null;
    if (events.next() != null) @panic("a record stood for two events");
    return event;
}

test "a key record comes through as the key it names" {
    const record: Record = .{ .key = .{
        .key_down = true,
        .virtual_key_code = 0x25,
        .virtual_scan_code = 0x4b,
    } };
    const event = oneRecord(record, false).?;
    try std.testing.expectEqual(key.Key.left, event.key.key);
    try std.testing.expectEqual(key.Kind.press, event.key.kind);
    try std.testing.expectEqual(Modifiers{}, event.key.mods);
    try std.testing.expectEqualStrings("", event.key.text());
}

test "a key record carries the character the layout produced" {
    const lower = oneRecord(.{ .key = .{
        .key_down = true,
        .virtual_key_code = 'A',
        .unicode_char = 'a',
    } }, false).?;
    try std.testing.expectEqual(key.Key{ .char = 'a' }, lower.key.key);
    try std.testing.expectEqualStrings("a", lower.key.text());

    const upper = oneRecord(.{ .key = .{
        .key_down = true,
        .virtual_key_code = 'A',
        .unicode_char = 'A',
        .control_key_state = ControlKeyState.shift,
    } }, false).?;
    try std.testing.expectEqual(key.Key{ .char = 'A' }, upper.key.key);
    try std.testing.expect(upper.key.mods.shift);
    try std.testing.expectEqualStrings("A", upper.key.text());

    // Control and A: the console folds the modifier into the character, and
    // the key comes back as the letter with the modifier beside it.
    const control = oneRecord(.{ .key = .{
        .key_down = true,
        .virtual_key_code = 'A',
        .unicode_char = 1,
        .control_key_state = ControlKeyState.left_ctrl,
    } }, false).?;
    try std.testing.expectEqual(key.Key{ .char = 'a' }, control.key.key);
    try std.testing.expect(control.key.mods.ctrl);
    try std.testing.expectEqualStrings("", control.key.text());
}

test "a key record coming up is dropped unless it is asked for" {
    const up: Record = .{ .key = .{
        .key_down = false,
        .virtual_key_code = 0x25,
    } };
    try std.testing.expectEqual(@as(?Event, null), oneRecord(up, false));

    const seen = oneRecord(up, true).?;
    try std.testing.expectEqual(key.Key.left, seen.key.key);
    try std.testing.expectEqual(key.Kind.release, seen.key.kind);
}

test "a key record that names no key at all is null" {
    // A record with no virtual key and no character: what a console sends
    // when a modifier is released on some keyboards.
    try std.testing.expectEqual(@as(?Event, null), oneRecord(.{ .key = .{
        .key_down = true,
    } }, false));

    // Half a surrogate pair is not a codepoint, and pairing is the caller's.
    try std.testing.expectEqual(@as(?Event, null), oneRecord(.{ .key = .{
        .key_down = true,
        .unicode_char = 0xd83d,
    } }, false));
    try std.testing.expectEqual(@as(?Event, null), oneRecord(.{ .key = .{
        .key_down = true,
        .unicode_char = 0xde00,
    } }, false));
}

test "a record keeps its repeat count for the caller to read" {
    const record: KeyRecord = .{
        .key_down = true,
        .virtual_key_code = 'A',
        .unicode_char = 'a',
        .repeat_count = 4,
    };
    // The translation is per record, so the count is left where it was.
    const event = oneRecord(.{ .key = record }, false).?;
    try std.testing.expectEqual(key.Key{ .char = 'a' }, event.key.key);
    try std.testing.expectEqual(@as(u16, 4), record.repeat_count);
}

test "the control-key state becomes the modifiers, in every combination" {
    const bits = [_]u32{
        ControlKeyState.shift,
        ControlKeyState.left_alt,
        ControlKeyState.left_ctrl,
    };
    for (0..8) |combination| {
        var state: u32 = 0;
        for (bits, 0..) |bit, i| {
            if (combination & (@as(usize, 1) << @intCast(i)) != 0) state |= bit;
        }
        const mods = modifiers(state);
        try std.testing.expectEqual(combination & 1 != 0, mods.shift);
        try std.testing.expectEqual(combination & 2 != 0, mods.alt);
        try std.testing.expectEqual(combination & 4 != 0, mods.ctrl);
        try std.testing.expect(!mods.super and !mods.hyper and !mods.meta);
    }
}

test "the sided modifier bits collapse, and the locks come through" {
    try std.testing.expect(modifiers(ControlKeyState.right_alt).alt);
    try std.testing.expect(modifiers(ControlKeyState.right_ctrl).ctrl);
    try std.testing.expect(modifiers(ControlKeyState.caps_lock).caps_lock);
    try std.testing.expect(modifiers(ControlKeyState.num_lock).num_lock);

    // Scroll lock and the enhanced-key bit have no field, and inventing one
    // would be a modifier the program never sees from any other terminal.
    try std.testing.expectEqual(Modifiers{}, modifiers(ControlKeyState.scroll_lock));
    try std.testing.expectEqual(Modifiers{}, modifiers(ControlKeyState.enhanced));
}

test "a mouse record counts from one, as every other report here does" {
    const press = oneRecord(.{ .mouse = .{
        .x = 0,
        .y = 0,
        .button_state = MouseRecord.button_1,
    } }, false).?;
    try std.testing.expectEqual(mouse.Button.left, press.mouse.button);
    try std.testing.expectEqual(@as(u32, 1), press.mouse.x);
    try std.testing.expectEqual(@as(u32, 1), press.mouse.y);
    try std.testing.expect(press.mouse.press and !press.mouse.motion);
    try std.testing.expect(!press.mouse.pixels);

    const far = oneRecord(.{ .mouse = .{ .x = 65535, .y = 65535 } }, false).?;
    try std.testing.expectEqual(@as(u32, 65536), far.mouse.x);
    try std.testing.expectEqual(@as(u32, 65536), far.mouse.y);
}

test "a mouse record names the button that is down, and none on a release" {
    const cases = [_]struct { state: u32, button: mouse.Button }{
        .{ .state = MouseRecord.button_1, .button = .left },
        .{ .state = MouseRecord.button_2, .button = .right },
        .{ .state = MouseRecord.button_3, .button = .middle },
        .{ .state = MouseRecord.button_4, .button = .button_8 },
        .{ .state = MouseRecord.button_5, .button = .button_9 },
    };
    for (cases) |case| {
        const event = oneRecord(.{ .mouse = .{ .button_state = case.state } }, false).?;
        try std.testing.expectEqual(case.button, event.mouse.button);
        try std.testing.expect(event.mouse.press);
    }

    // A decoder that did not see the press has no previous bit to name.
    const release = oneRecord(.{ .mouse = .{} }, false).?;
    try std.testing.expectEqual(mouse.Button.none, release.mouse.button);
    try std.testing.expect(!release.mouse.press);
}

test "mouse button transitions name the button that changed" {
    var decoder: Decoder = .{};

    const left = single(&decoder, .{ .mouse = .{
        .button_state = MouseRecord.button_1,
    } }).?;
    try std.testing.expectEqual(mouse.Button.left, left.mouse.button);
    try std.testing.expect(left.mouse.press);

    const right = single(&decoder, .{ .mouse = .{
        .button_state = MouseRecord.button_1 | MouseRecord.button_2,
    } }).?;
    try std.testing.expectEqual(mouse.Button.right, right.mouse.button);
    try std.testing.expect(right.mouse.press);

    const released = single(&decoder, .{ .mouse = .{
        .button_state = MouseRecord.button_1,
    } }).?;
    try std.testing.expectEqual(mouse.Button.right, released.mouse.button);
    try std.testing.expect(!released.mouse.press);
}

test "a double click names the button that clicked, whichever others are held" {
    var decoder: Decoder = .{};
    _ = single(&decoder, .{ .mouse = .{ .button_state = MouseRecord.button_1 } });
    const twice = single(&decoder, .{ .mouse = .{
        .button_state = MouseRecord.button_1 | MouseRecord.button_2,
        .event_flags = MouseRecord.double_click,
    } }).?;
    try std.testing.expectEqual(mouse.Button.right, twice.mouse.button);
    try std.testing.expect(twice.mouse.press);

    // Alone, and with no record before it that says the button was up.
    const alone = oneRecord(.{ .mouse = .{
        .button_state = MouseRecord.button_2,
        .event_flags = MouseRecord.double_click,
    } }, false).?;
    try std.testing.expectEqual(mouse.Button.right, alone.mouse.button);
    try std.testing.expect(alone.mouse.press);
}

test "a mouse record says when the pointer moved" {
    const drag = oneRecord(.{ .mouse = .{
        .button_state = MouseRecord.button_1,
        .event_flags = MouseRecord.moved,
    } }, false).?;
    try std.testing.expect(drag.mouse.motion and drag.mouse.press);
    try std.testing.expectEqual(mouse.Button.left, drag.mouse.button);

    const hover = oneRecord(.{ .mouse = .{
        .event_flags = MouseRecord.moved,
    } }, false).?;
    try std.testing.expect(hover.mouse.motion and hover.mouse.press);
    try std.testing.expectEqual(mouse.Button.none, hover.mouse.button);
}

test "a mouse record turns the wheel distance into a direction" {
    // The distance is signed and lives in the high word: 120 away from the
    // user, -120 towards.
    const up = oneRecord(.{ .mouse = .{
        .button_state = 0x0078_0000,
        .event_flags = MouseRecord.wheeled,
    } }, false).?;
    try std.testing.expectEqual(mouse.Button.wheel_up, up.mouse.button);
    try std.testing.expect(up.mouse.press);

    const down = oneRecord(.{ .mouse = .{
        .button_state = 0xff88_0000,
        .event_flags = MouseRecord.wheeled,
    } }, false).?;
    try std.testing.expectEqual(mouse.Button.wheel_down, down.mouse.button);

    const right = oneRecord(.{ .mouse = .{
        .button_state = 0x0078_0000,
        .event_flags = MouseRecord.hwheeled,
    } }, false).?;
    try std.testing.expectEqual(mouse.Button.wheel_right, right.mouse.button);

    const left = oneRecord(.{ .mouse = .{
        .button_state = 0xff88_0000,
        .event_flags = MouseRecord.hwheeled,
    } }, false).?;
    try std.testing.expectEqual(mouse.Button.wheel_left, left.mouse.button);
}

test "a mouse record carries the modifiers that were held" {
    const event = oneRecord(.{ .mouse = .{
        .button_state = MouseRecord.button_1,
        .control_key_state = ControlKeyState.shift | ControlKeyState.left_ctrl,
    } }, false).?;
    try std.testing.expect(event.mouse.shift and event.mouse.ctrl and !event.mouse.alt);
}

test "a window buffer size record is a resize in characters" {
    const event = oneRecord(.{ .window_buffer_size = .{
        .cols = 80,
        .rows = 24,
    } }, false).?;
    try std.testing.expectEqual(@as(u32, 24), event.resize.rows);
    try std.testing.expectEqual(@as(u32, 80), event.resize.cols);
    // A console has no pixels to report.
    try std.testing.expectEqual(@as(u32, 0), event.resize.xpixels);
    try std.testing.expectEqual(@as(u32, 0), event.resize.ypixels);
}

test "a record that stands for nothing a program acts on is null" {
    try std.testing.expectEqual(@as(?Event, null), oneRecord(.other, false));
    try std.testing.expectEqual(@as(?Event, null), oneRecord(.other, true));
}

test "every virtual key this package names maps to one key and back" {
    // No two virtual keys that name different keys collide, and the unsided
    // codes land on the left-hand key.
    try std.testing.expectEqual(key.Key.left_shift, keyFromVirtualKey(0x10).?);
    try std.testing.expectEqual(key.Key.left_shift, keyFromVirtualKey(0xa0).?);
    try std.testing.expectEqual(key.Key.right_shift, keyFromVirtualKey(0xa1).?);
    try std.testing.expectEqual(key.Key{ .f = 1 }, keyFromVirtualKey(0x70).?);
    try std.testing.expectEqual(key.Key{ .f = 24 }, keyFromVirtualKey(0x87).?);
    try std.testing.expectEqual(key.Key.kp_0, keyFromVirtualKey(0x60).?);
    try std.testing.expectEqual(key.Key.kp_9, keyFromVirtualKey(0x69).?);

    // The letters and digits are deliberately absent: the character field
    // says what they produced.
    try std.testing.expectEqual(@as(?key.Key, null), keyFromVirtualKey('A'));
    try std.testing.expectEqual(@as(?key.Key, null), keyFromVirtualKey('0'));
    try std.testing.expectEqual(@as(?key.Key, null), keyFromVirtualKey(0));
    try std.testing.expectEqual(@as(?key.Key, null), keyFromVirtualKey(0xffff));
}

test "a record pairs the halves of a character outside the basic plane" {
    var decoder: Decoder = .{};

    // The high half alone is not a codepoint and not a key.
    try std.testing.expectEqual(@as(?Event, null), single(&decoder, .{ .key = .{
        .key_down = true,
        .unicode_char = 0xd83d,
    } }));

    const paired = single(&decoder, .{ .key = .{
        .key_down = true,
        .unicode_char = 0xde42,
    } }).?;
    try std.testing.expectEqual(key.Key{ .char = 0x1f642 }, paired.key.key);
    try std.testing.expectEqualStrings("\u{1f642}", paired.key.text());

    // A half that never finds its other is dropped when anything else
    // arrives, rather than joining the next character.
    try std.testing.expectEqual(@as(?Event, null), single(&decoder, .{ .key = .{
        .key_down = true,
        .unicode_char = 0xd83d,
    } }));
    const after = single(&decoder, .{ .key = .{
        .key_down = true,
        .virtual_key_code = 'A',
        .unicode_char = 'a',
    } }).?;
    try std.testing.expectEqual(key.Key{ .char = 'a' }, after.key.key);

    // And a low half with nothing in front of it is nothing.
    try std.testing.expectEqual(@as(?Event, null), single(&decoder, .{ .key = .{
        .key_down = true,
        .unicode_char = 0xde42,
    } }));

    // `reset` forgets a half-arrived character.
    try std.testing.expectEqual(@as(?Event, null), single(&decoder, .{ .key = .{
        .key_down = true,
        .unicode_char = 0xd83d,
    } }));
    decoder.reset();
    try std.testing.expectEqual(@as(?Event, null), single(&decoder, .{ .key = .{
        .key_down = true,
        .unicode_char = 0xde42,
    } }));
}

test "a record reads the character composed with Alt and the keypad" {
    var decoder: Decoder = .{};

    // Alt down is a keypress; the keypad digits under it are not.
    const alt_down = single(&decoder, .{ .key = .{
        .key_down = true,
        .virtual_key_code = 0x12,
        .control_key_state = ControlKeyState.left_alt,
    } }).?;
    try std.testing.expectEqual(key.Key.left_alt, alt_down.key.key);

    for ([_]u16{ 0x61, 0x67 }) |digit| {
        try std.testing.expectEqual(@as(?Event, null), single(&decoder, .{ .key = .{
            .key_down = true,
            .virtual_key_code = digit,
            .control_key_state = ControlKeyState.left_alt,
        } }));
    }

    // The character rides the Alt key coming up, and it is a press.
    const composed = single(&decoder, .{ .key = .{
        .key_down = false,
        .virtual_key_code = 0x12,
        .unicode_char = 0xe9,
    } }).?;
    try std.testing.expectEqual(key.Key{ .char = 0xe9 }, composed.key.key);
    try std.testing.expectEqual(key.Kind.press, composed.key.kind);
    try std.testing.expectEqualStrings("\u{e9}", composed.key.text());

    // A keypad digit with Alt and something else is a chord, and reported.
    const chord = single(&decoder, .{ .key = .{
        .key_down = true,
        .virtual_key_code = 0x61,
        .control_key_state = ControlKeyState.left_alt | ControlKeyState.left_ctrl,
    } }).?;
    try std.testing.expectEqual(key.Key.kp_1, chord.key.key);
    try std.testing.expect(chord.key.mods.alt and chord.key.mods.ctrl);
}

test "a keypad digit of an Alt composition is reported neither down nor up" {
    const Step = struct { vk: u16, unit: u16 = 0, state: u32 = 0, down: bool, want: ?KeyEvent = null };
    const alt = ControlKeyState.left_alt;
    const alt_press: KeyEvent = .{ .key = .left_alt, .mods = .{ .alt = true } };
    var composed: KeyEvent = .{ .key = .{ .char = 0xe9 } };
    key.setText(&composed, "\u{e9}");

    const runs = [_][]const Step{
        // Each digit up before the Alt key.
        &.{
            .{ .vk = 0x12, .state = alt, .down = true, .want = alt_press },
            .{ .vk = 0x61, .state = alt, .down = true },
            .{ .vk = 0x61, .state = alt, .down = false },
            .{ .vk = 0x12, .unit = 0xe9, .down = false, .want = composed },
        },
        // The last digit up after it.
        &.{
            .{ .vk = 0x12, .state = alt, .down = true, .want = alt_press },
            .{ .vk = 0x61, .state = alt, .down = true },
            .{ .vk = 0x12, .unit = 0xe9, .down = false, .want = composed },
            .{ .vk = 0x61, .down = false },
        },
        // A digit that went down before Alt was a keypress, and is released.
        &.{
            .{ .vk = 0x61, .down = true, .want = .{ .key = .kp_1 } },
            .{ .vk = 0x12, .state = alt, .down = true, .want = alt_press },
            .{ .vk = 0x61, .state = alt, .down = false, .want = .{ .key = .kp_1, .mods = .{ .alt = true }, .kind = .release } },
        },
    };
    for (runs) |run| {
        var decoder: Decoder = .{ .report_key_up = true };
        for (run) |step| {
            const event = single(&decoder, .{ .key = .{
                .key_down = step.down,
                .virtual_key_code = step.vk,
                .unicode_char = step.unit,
                .control_key_state = step.state,
            } });
            const got: ?KeyEvent = if (event) |e| e.key else null;
            try std.testing.expectEqual(step.want, got);
        }
        try std.testing.expectEqual(@as(u10, 0), decoder.state.composing_digits);
    }
}

test "a control code composed with Alt and the keypad is the key it names" {
    const cases = [_]struct { unit: u16, key: key.Key, mods: Modifiers }{
        .{ .unit = 0x08, .key = .backspace, .mods = .{ .ctrl = true } },
        .{ .unit = 0x09, .key = .tab, .mods = .{} },
        .{ .unit = 0x0d, .key = .enter, .mods = .{} },
        .{ .unit = 0x1b, .key = .escape, .mods = .{} },
        .{ .unit = 0x7f, .key = .backspace, .mods = .{} },
        .{ .unit = 0x01, .key = .{ .char = 'a' }, .mods = .{ .ctrl = true } },
    };
    for (cases) |case| {
        const ev = oneRecord(.{ .key = .{
            .key_down = false,
            .virtual_key_code = 0x12,
            .unicode_char = case.unit,
        } }, false).?.key;
        try std.testing.expectEqual(case.key, ev.key);
        try std.testing.expectEqual(case.mods, ev.mods);
        try std.testing.expectEqual(key.Kind.press, ev.kind);
        try std.testing.expectEqualStrings("", ev.text());
    }
}

test "an astral character composed with Alt is a press" {
    var decoder: Decoder = .{};

    try std.testing.expectEqual(@as(?Event, null), single(&decoder, .{ .key = .{
        .key_down = false,
        .virtual_key_code = 0x12,
        .unicode_char = 0xd83d,
    } }));

    const composed = single(&decoder, .{ .key = .{
        .key_down = false,
        .virtual_key_code = 0x12,
        .unicode_char = 0xde42,
    } }).?;
    try std.testing.expectEqual(key.Key{ .char = 0x1f642 }, composed.key.key);
    try std.testing.expectEqual(key.Kind.press, composed.key.kind);
    try std.testing.expectEqualStrings("\u{1f642}", composed.key.text());
}

test "AltGr astral text keeps the character and ordinary modifiers" {
    for ([_]u32{ ControlKeyState.left_ctrl, ControlKeyState.right_ctrl }) |ctrl| {
        const state = ControlKeyState.right_alt | ctrl |
            ControlKeyState.shift | ControlKeyState.caps_lock;
        var decoder: Decoder = .{};
        var high = decoder.feed(.{ .key = .{
            .key_down = true,
            .unicode_char = 0xd83d,
            .control_key_state = state,
        } });
        try std.testing.expectEqual(@as(?Event, null), high.next());
        var low = decoder.feed(.{ .key = .{
            .key_down = true,
            .unicode_char = 0xde00,
            .control_key_state = state,
        } });
        const event = low.next().?.key;
        try std.testing.expectEqual(key.Key{ .char = 0x1f600 }, event.key);
        try std.testing.expectEqual(Modifiers{ .shift = true, .caps_lock = true }, event.mods);
        try std.testing.expectEqualStrings("\xf0\x9f\x98\x80", event.text());
        try std.testing.expectEqual(@as(?Event, null), low.next());
    }
}

test "a record reads AltGr as the character, not as control and alt" {
    const altgr = oneRecord(.{ .key = .{
        .key_down = true,
        .virtual_key_code = 'Q',
        .unicode_char = '@',
        .control_key_state = ControlKeyState.right_alt | ControlKeyState.left_ctrl,
    } }, false).?;
    try std.testing.expectEqual(key.Key{ .char = '@' }, altgr.key.key);
    try std.testing.expect(!altgr.key.mods.alt and !altgr.key.mods.ctrl);
    try std.testing.expectEqualStrings("@", altgr.key.text());

    // Right alt and control with no character is the chord it looks like.
    const chord = oneRecord(.{ .key = .{
        .key_down = true,
        .virtual_key_code = 0x70,
        .control_key_state = ControlKeyState.right_alt | ControlKeyState.left_ctrl,
    } }, false).?;
    try std.testing.expectEqual(key.Key{ .f = 1 }, chord.key.key);
    try std.testing.expect(chord.key.mods.alt and chord.key.mods.ctrl);
}

test "Decoder folds the modifier records that precede AltGr text" {
    const ctrl = ControlKeyState.left_ctrl;
    const altgr = ctrl | ControlKeyState.right_alt | ControlKeyState.enhanced;
    const shifted_altgr = altgr | ControlKeyState.shift;

    const cases = [_]struct {
        records: []const Record,
        report_key_up: bool = false,
        expected_kinds: []const key.Kind,
        shifted: bool = false,
    }{
        .{
            .records = &.{
                .{ .key = .{ .key_down = true, .virtual_key_code = 0x11, .control_key_state = ctrl } },
                .{ .key = .{ .key_down = true, .virtual_key_code = 0x12, .control_key_state = altgr } },
                .{ .key = .{ .key_down = true, .virtual_key_code = 'Q', .unicode_char = '@', .control_key_state = altgr } },
            },
            .expected_kinds = &.{.press},
        },
        .{
            .records = &.{
                .{ .key = .{ .key_down = true, .virtual_key_code = 0xa2, .control_key_state = ctrl } },
                .{ .key = .{ .key_down = true, .virtual_key_code = 0xa5, .control_key_state = altgr } },
                .{ .key = .{ .key_down = true, .virtual_key_code = 'Q', .unicode_char = '@', .control_key_state = altgr } },
                .{ .key = .{ .key_down = false, .virtual_key_code = 'Q', .unicode_char = '@', .control_key_state = altgr } },
                .{ .key = .{ .key_down = false, .virtual_key_code = 0xa5, .control_key_state = ctrl } },
                .{ .key = .{ .key_down = false, .virtual_key_code = 0xa2 } },
            },
            .report_key_up = true,
            .expected_kinds = &.{ .press, .release },
        },
        .{
            .records = &.{
                .{ .key = .{ .key_down = true, .virtual_key_code = 0x11, .control_key_state = ctrl } },
                .{ .key = .{ .key_down = true, .virtual_key_code = 0x12, .control_key_state = shifted_altgr } },
                .{ .key = .{ .key_down = true, .virtual_key_code = 'Q', .unicode_char = '@', .control_key_state = shifted_altgr } },
            },
            .expected_kinds = &.{.press},
            .shifted = true,
        },
    };

    // These are record simulations. The test suite cannot read a real
    // Windows console on every host it runs on.
    for (cases) |case| {
        var decoder: Decoder = .{ .report_key_up = case.report_key_up };
        var seen: [8]KeyEvent = undefined;
        var count: usize = 0;
        for (case.records) |record| {
            var events = decoder.feed(record);
            while (events.next()) |event| {
                seen[count] = event.key;
                count += 1;
            }
        }
        try std.testing.expectEqual(case.expected_kinds.len, count);
        for (seen[0..count], case.expected_kinds) |event, kind| {
            try std.testing.expectEqual(key.Key{ .char = '@' }, event.key);
            try std.testing.expectEqual(kind, event.kind);
            try std.testing.expectEqual(case.shifted, event.mods.shift);
            try std.testing.expect(!event.mods.ctrl and !event.mods.alt);
            try std.testing.expectEqualStrings("@", event.text());
        }
    }
}

test "Decoder.flush settles a Ctrl press outside the AltGr window" {
    var decoder: Decoder = .{};
    try std.testing.expectEqual(@as(?Event, null), single(&decoder, .{ .key = .{
        .key_down = true,
        .virtual_key_code = 0x11,
        .control_key_state = ControlKeyState.left_ctrl,
    } }));

    const event = decoder.flush().?.key;
    try std.testing.expectEqual(key.Key.left_ctrl, event.key);
    try std.testing.expectEqual(key.Kind.press, event.kind);
    try std.testing.expect(event.mods.ctrl);
    try std.testing.expectEqual(@as(?Event, null), decoder.flush());
}

test "the AltGr window is the 50 ms Windows Terminal waits" {
    try std.testing.expectEqual(@as(i64, 50), Decoder.altgr_window.toMilliseconds());
    try std.testing.expectEqual(@as(i96, 50 * std.time.ns_per_ms), Decoder.altgr_window.nanoseconds);
}

/// Every event `records` stand for, through one decoder, then what `flush`
/// settles after the last of them.
fn feedAll(decoder: *Decoder, records: []const Record, out: []Event) []Event {
    var count: usize = 0;
    for (records) |record| {
        var events = decoder.feed(record);
        while (events.next()) |event| {
            out[count] = event;
            count += 1;
        }
    }
    if (decoder.flush()) |event| {
        out[count] = event;
        count += 1;
    }
    return out[0..count];
}

const ctrl_press: Record = .{ .key = .{
    .key_down = true,
    .virtual_key_code = 0x11,
    .control_key_state = ControlKeyState.left_ctrl,
} };

fn expectCtrlPressEvent(event: Event) !void {
    try std.testing.expectEqual(key.Key.left_ctrl, event.key.key);
    try std.testing.expectEqual(key.Kind.press, event.key.kind);
    try std.testing.expect(event.key.mods.ctrl);
}

test "Decoder reports a held Ctrl press before the key it modifies" {
    // The Ctrl press is held in case right Alt follows. What follows is C,
    // so the press was a press, and it comes out ahead of control and C.
    var decoder: Decoder = .{};
    var out: [4]Event = undefined;
    const events = feedAll(&decoder, &.{ ctrl_press, .{ .key = .{
        .key_down = true,
        .virtual_key_code = 'C',
        .unicode_char = 0x03,
        .control_key_state = ControlKeyState.left_ctrl,
    } } }, &out);
    try std.testing.expectEqual(@as(usize, 2), events.len);
    try expectCtrlPressEvent(events[0]);
    try std.testing.expectEqual(key.Key{ .char = 'c' }, events[1].key.key);
    try std.testing.expect(events[1].key.mods.ctrl);
}

test "Decoder reports a Ctrl tap as a press and then its release" {
    const ctrl_release: Record = .{ .key = .{ .virtual_key_code = 0x11 } };

    var reporting: Decoder = .{ .report_key_up = true };
    var out: [4]Event = undefined;
    const both = feedAll(&reporting, &.{ ctrl_press, ctrl_release }, &out);
    try std.testing.expectEqual(@as(usize, 2), both.len);
    try expectCtrlPressEvent(both[0]);
    try std.testing.expectEqual(key.Key.left_ctrl, both[1].key.key);
    try std.testing.expectEqual(key.Kind.release, both[1].key.kind);

    var pressing: Decoder = .{};
    const press = feedAll(&pressing, &.{ ctrl_press, ctrl_release }, &out);
    try std.testing.expectEqual(@as(usize, 1), press.len);
    try expectCtrlPressEvent(press[0]);
}

test "Decoder reports every press of a Ctrl key held down" {
    // A held key repeats. Each repeat is held in its turn and settled by the
    // next, so three presses in are three out, in order.
    var decoder: Decoder = .{};
    var out: [4]Event = undefined;
    const events = feedAll(&decoder, &.{ ctrl_press, ctrl_press, ctrl_press }, &out);
    try std.testing.expectEqual(@as(usize, 3), events.len);
    for (events) |event| try expectCtrlPressEvent(event);
}

test "Decoder settles a held Ctrl press before a mouse or size record" {
    var out: [4]Event = undefined;

    var clicked: Decoder = .{};
    const click = feedAll(&clicked, &.{ ctrl_press, .{ .mouse = .{
        .button_state = MouseRecord.button_1,
        .control_key_state = ControlKeyState.left_ctrl,
    } } }, &out);
    try std.testing.expectEqual(@as(usize, 2), click.len);
    try expectCtrlPressEvent(click[0]);
    try std.testing.expectEqual(mouse.Button.left, click[1].mouse.button);
    try std.testing.expect(click[1].mouse.ctrl);

    var sized: Decoder = .{};
    const size = feedAll(&sized, &.{ ctrl_press, .{ .window_buffer_size = .{
        .cols = 80,
        .rows = 24,
    } } }, &out);
    try std.testing.expectEqual(@as(usize, 2), size.len);
    try expectCtrlPressEvent(size[0]);
    try std.testing.expectEqual(@as(u16, 80), size[1].resize.cols);

    // A menu or focus record stands for nothing, and settles nothing.
    var focused: Decoder = .{};
    var none = focused.feed(ctrl_press);
    try std.testing.expectEqual(@as(?Event, null), none.next());
    none = focused.feed(.other);
    try std.testing.expectEqual(@as(?Event, null), none.next());
    try expectCtrlPressEvent(focused.flush().?);
}

test "Decoder hides only AltGr's own keys while it is held" {
    const altgr = ControlKeyState.left_ctrl | ControlKeyState.right_alt;
    const enhanced = ControlKeyState.enhanced;
    const altgr_pair = [_]Record{
        ctrl_press,
        .{ .key = .{ .key_down = true, .virtual_key_code = 0x12, .control_key_state = altgr | enhanced } },
    };
    var out: [8]Event = undefined;

    // Its own keys repeating, while it is held: nothing.
    var repeating: Decoder = .{};
    try std.testing.expectEqual(@as(usize, 0), feedAll(&repeating, &(altgr_pair ++ [_]Record{
        .{ .key = .{ .key_down = true, .virtual_key_code = 0x11, .control_key_state = altgr } },
        .{ .key = .{ .key_down = true, .virtual_key_code = 0x12, .control_key_state = altgr | enhanced } },
    }), &out).len);

    // Right Ctrl is the unsided code with the enhanced bit, and left Alt the
    // unsided code without it. Neither is AltGr's, and both are reported.
    var right_ctrl: Decoder = .{};
    const ctrl = feedAll(&right_ctrl, &(altgr_pair ++ [_]Record{.{ .key = .{
        .key_down = true,
        .virtual_key_code = 0x11,
        .control_key_state = altgr | ControlKeyState.right_ctrl | enhanced,
    } }}), &out);
    try std.testing.expectEqual(@as(usize, 1), ctrl.len);
    try std.testing.expectEqual(key.Kind.press, ctrl[0].key.kind);
    try std.testing.expect(ctrl[0].key.mods.ctrl);

    var left_alt: Decoder = .{};
    const alt = feedAll(&left_alt, &(altgr_pair ++ [_]Record{.{ .key = .{
        .key_down = true,
        .virtual_key_code = 0x12,
        .control_key_state = altgr | ControlKeyState.left_alt,
    } }}), &out);
    try std.testing.expectEqual(@as(usize, 1), alt.len);
    try std.testing.expectEqual(key.Key.left_alt, alt[0].key.key);
    try std.testing.expectEqual(key.Kind.press, alt[0].key.kind);
}

test "Decoder lets AltGr go when a record says it is not held" {
    // AltGr's releases went to another window. The next record says neither
    // key is down, and after it right Alt is a key of its own again.
    var decoder: Decoder = .{};
    var out: [4]Event = undefined;
    const events = feedAll(&decoder, &.{
        ctrl_press,
        .{ .key = .{
            .key_down = true,
            .virtual_key_code = 0x12,
            .control_key_state = ControlKeyState.left_ctrl | ControlKeyState.right_alt |
                ControlKeyState.enhanced,
        } },
        .{ .key = .{ .key_down = true, .virtual_key_code = 'A', .unicode_char = 'a' } },
        .{ .key = .{
            .key_down = true,
            .virtual_key_code = 0xa5,
            .control_key_state = ControlKeyState.right_alt | ControlKeyState.enhanced,
        } },
    }, &out);
    try std.testing.expectEqual(@as(usize, 2), events.len);
    try std.testing.expectEqual(key.Key{ .char = 'a' }, events[0].key.key);
    try std.testing.expectEqual(key.Key.right_alt, events[1].key.key);
    try std.testing.expect(events[1].key.mods.alt);
}

test "fuzz Decoder" {
    // The property: no field value panics or overflows, a key that comes back
    // carries valid UTF-8 and never a surrogate, a mouse report is inside the
    // coordinate space, and the same record translates the same way twice
    // through a decoder that has seen nothing else.
    const fuzz = @import("shakedown");
    const property = struct {
        fn holds(a: u16, b: u16, c: u16, d: u16, state: u32) !void {
            const records = [_]Record{
                .{ .key = .{
                    .key_down = a & 1 != 0,
                    .repeat_count = b,
                    .virtual_key_code = c,
                    .virtual_scan_code = d,
                    .unicode_char = a,
                    .control_key_state = state,
                } },
                .{ .mouse = .{
                    .x = a,
                    .y = b,
                    .button_state = state,
                    .control_key_state = state,
                    .event_flags = c,
                } },
                .{ .window_buffer_size = .{ .cols = a, .rows = b } },
                .other,
            };

            for (records) |record| for ([_]bool{ false, true }) |key_up| {
                const event = oneRecord(record, key_up) orelse continue;
                try std.testing.expectEqual(event, oneRecord(record, key_up).?);
                switch (event) {
                    .key => |ev| {
                        try std.testing.expect(std.unicode.utf8ValidateSlice(ev.text()));
                        switch (ev.key) {
                            .char => |cp| try std.testing.expect(
                                cp < 0xd800 or cp > 0xdfff,
                            ),
                            else => {},
                        }
                        if (!key_up) try std.testing.expect(ev.kind == .press);
                    },
                    .mouse => |ev| {
                        try std.testing.expect(ev.x >= 1 and ev.x <= 65536);
                        try std.testing.expect(ev.y >= 1 and ev.y <= 65536);
                        try std.testing.expect(!ev.pixels);
                    },
                    .resize => |size| {
                        try std.testing.expect(size.rows <= 65535);
                        try std.testing.expect(size.cols <= 65535);
                    },
                }
            };
        }

        fn body(_: void, case: *fuzz.Case) !void {
            const s = case.source;
            try holds(
                fuzz.gen.int(s, u16),
                fuzz.gen.int(s, u16),
                fuzz.gen.int(s, u16),
                fuzz.gen.int(s, u16),
                fuzz.gen.int(s, u32),
            );
        }
    };
    // A key down, an Alt-less F-key, a lone high surrogate, every field at
    // its largest, and none of them set.
    try property.holds(1, 1, 0x25, 0x4b, 0);
    try property.holds(0x61, 3, 0x41, 0x1e, 0x10);
    try property.holds(0xd800, 1, 0, 0, 0);
    try property.holds(0xffff, 0xffff, 0xffff, 0xffff, 0xffff_ffff);
    try property.holds(0, 0, 0, 0, 0);
    try fuzz.check(std.testing.allocator, {}, property.body, .{});
}

test "fuzz a run of records through one decoder" {
    // The property: a decoder that keeps state across records never panics,
    // never overflows, and never hands back a surrogate half as a key --
    // whatever order the halves and the Alt compositions arrive in. And a
    // left-Ctrl press it holds for AltGr is never lost: unless the record
    // after it is AltGr's right-Alt press, the Ctrl press is the first thing
    // that record gives back, or what `flush` gives back after the last one.
    const fuzz = @import("shakedown");
    const property = struct {
        fn holds(report_key_up: bool, records: []const KeyRecord) !void {
            var decoder: Decoder = .{ .report_key_up = report_key_up };
            var ctrl_held = false;
            for (records) |r| {
                const ctrl_due = ctrl_held and !isAltGrRightAltPress(r);
                ctrl_held = isPossibleAltGrCtrlPress(r);

                var events = decoder.feed(.{ .key = r });
                if (ctrl_due) try expectCtrlPress(events.next());
                while (events.next()) |event| switch (event) {
                    .key => |ev| {
                        try std.testing.expect(std.unicode.utf8ValidateSlice(ev.text()));
                        switch (ev.key) {
                            .char => |cp| try std.testing.expect(cp < 0xd800 or cp > 0xdfff),
                            else => {},
                        }
                    },
                    else => {},
                };
            }
            if (ctrl_held) try expectCtrlPress(decoder.flush());
            try std.testing.expectEqual(@as(?Event, null), decoder.flush());
        }

        fn expectCtrlPress(event: ?Event) !void {
            const ev = (event orelse return error.TestExpectedCtrlPress).key;
            try std.testing.expectEqual(key.Key.left_ctrl, ev.key);
            try std.testing.expectEqual(key.Kind.press, ev.kind);
        }

        fn body(_: void, case: *fuzz.Case) !void {
            const s = case.source;
            var records: [8]KeyRecord = undefined;
            const count = fuzz.gen.intRange(s, usize, 0, records.len);
            for (records[0..count]) |*r| r.* = .{
                .key_down = fuzz.gen.boolean(s),
                .virtual_key_code = fuzz.gen.int(s, u16),
                .unicode_char = fuzz.gen.int(s, u16),
                .control_key_state = fuzz.gen.int(s, u16),
            };
            try holds(fuzz.gen.boolean(s), records[0..count]);
        }
    };
    // Each of these, with releases dropped and with releases reported.
    const examples = [_][]const KeyRecord{
        // A lone high surrogate, then a lone low one.
        &.{
            .{ .key_down = true, .virtual_key_code = 0, .unicode_char = 0xd800, .control_key_state = 0 },
            .{ .key_down = true, .virtual_key_code = 0, .unicode_char = 0xde42, .control_key_state = 0 },
        },
        // Alt held, then its release carrying a character.
        &.{
            .{ .key_down = true, .virtual_key_code = 0x12, .unicode_char = 0, .control_key_state = 2 },
            .{ .key_down = false, .virtual_key_code = 0x12, .unicode_char = 0xe9, .control_key_state = 0 },
        },
        &.{.{ .key_down = true, .virtual_key_code = 0x51, .unicode_char = 0x40, .control_key_state = 9 }},
        &.{.{ .key_down = false, .virtual_key_code = 0, .unicode_char = 0, .control_key_state = 0 }},
        // A left-Ctrl press, then control and C.
        &.{
            .{ .key_down = true, .virtual_key_code = 0x11, .unicode_char = 0, .control_key_state = 8 },
            .{ .key_down = true, .virtual_key_code = 0x43, .unicode_char = 3, .control_key_state = 8 },
        },
        // A left-Ctrl press and its release.
        &.{
            .{ .key_down = true, .virtual_key_code = 0x11, .unicode_char = 0, .control_key_state = 8 },
            .{ .key_down = false, .virtual_key_code = 0x11, .unicode_char = 0, .control_key_state = 0 },
        },
    };
    for (examples) |records| for ([_]bool{ false, true }) |report_key_up| try property.holds(report_key_up, records);
    try fuzz.check(std.testing.allocator, {}, property.body, .{});
}
