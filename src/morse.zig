//! Terminal control sequences as typed writers and parsers.
//!
//! Every writer takes a `*std.Io.Writer`, writes protocol bytes, and returns
//! without flushing: batching is the caller's, because a repaint is many
//! sequences and one write. No writer allocates its own storage or keeps state, so a
//! program's terminal state stays where the program can see it.
//!
//! Every parser takes a whole sequence as `[]const u8` and returns null for
//! anything it does not recognise — never an error. A terminal's input is
//! untrusted and often truncated, and there is nothing a caller can do with a
//! taxonomy of malformed. What a parser returns borrows from the bytes it was
//! given, and is valid for exactly as long as they are.
//!
//! `KeyParser` remembers half a sequence between reads in a buffer the caller
//! owns and can see. It decides where a sequence ends, then reads the keys,
//! mouse reports and replies that share that stream. `console.Decoder` holds
//! the keyboard and mouse state of Windows console records; those records
//! arrive already framed. Neither owns a handle or reads input itself.
//!
//! `morse` does not read the terminal, does not size the screen, does not
//! manage the termios state, and holds no capability database. It turns
//! intent into bytes and bytes back into intent.

const std = @import("std");
const Self = @This();

const clipboard = @import("clipboard.zig");
const cursor = @import("cursor.zig");
const device = @import("device.zig");
const framing = @import("framing.zig");
const iterm = @import("iterm.zig");
const key = @import("key.zig");
const key_encode = @import("key/encode.zig");
const key_shortcut = @import("key/shortcut.zig");
const mode = @import("mode.zig");
const mouse_events = @import("mouse.zig");
const multicursor = @import("multicursor.zig");
const notifications = @import("notify.zig");
const osc = @import("osc.zig");
const passing = @import("passthrough.zig");
const probing = @import("probe.zig");
const query = @import("query.zig");
const replies = @import("reply.zig");
const sixels = @import("sixel.zig");
const status = @import("status.zig");
const strings = @import("strings.zig");
const stripping = @import("strip.zig");
const style = @import("style.zig");
const tcap = @import("tcap.zig");
const texts = @import("text.zig");

//=========================================================================
// Titles and hyperlinks.
//=========================================================================

/// Refuses C0 and C1 controls and DEL in caller text before writing anything.
pub const checkText = strings.checkText;
/// Explicitly strips C0 and C1 controls and DEL into caller-owned storage.
pub const printable = strings.printable;
/// A string writer failure, including `ControlInText`.
pub const TextError = strings.TextError;
/// `checkText` found a C0 control, DEL or a C1 control.
pub const CheckTextError = strings.CheckTextError;
/// `printable`'s buffer is too short for the text it keeps.
pub const PrintableError = strings.PrintableError;

/// Sets the window title: `OSC 2 ; text BEL`.
pub const title = osc.title;
/// Sets the icon name, the short label shown where a title will not fit.
pub const iconName = osc.iconName;
/// Pushes the window title onto the terminal's title stack.
pub const titlePush = osc.titlePush;
/// Pops the window title off the terminal's title stack.
pub const titlePop = osc.titlePop;
/// Tells the terminal which directory is current (OSC 7).
pub const workingDirectory = osc.workingDirectory;
/// Opens an OSC 8 hyperlink, optionally with a `key=value` parameter list.
pub const hyperlinkStart = osc.hyperlinkStart;
/// Closes the hyperlink opened by `hyperlinkStart`.
pub const hyperlinkEnd = osc.hyperlinkEnd;
/// Writes one piece of text as a hyperlink.
pub const hyperlink = osc.hyperlink;
/// One OSC 8 read back: its params and its URI.
pub const Hyperlink = osc.Hyperlink;
/// Reads the body of an OSC 8, the inverse of `hyperlinkStart`.
pub const parseHyperlink = osc.parseHyperlink;

//=========================================================================
// Text sizing, OSC 66.
//=========================================================================

/// Where fractionally scaled text sits in its block, vertically.
pub const VerticalAlign = osc.VerticalAlign;
/// The same horizontally.
pub const HorizontalAlign = osc.HorizontalAlign;
/// How big a piece of text is drawn, and in how many cells.
pub const TextSize = osc.TextSize;
/// Draws text at a size, and says how many cells it takes (OSC 66).
pub const textSize = osc.textSize;
/// The most text one OSC 66 sequence may carry.
pub const text_size_max = osc.text_size_max;
/// One OSC 66 read back: its size and its text.
pub const SizedText = osc.SizedText;
/// Reads the body of an OSC 66, the inverse of `textSize`.
pub const parseTextSize = osc.parseTextSize;

//=========================================================================
// Semantic prompt marks, OSC 133.
//=========================================================================

/// Marks the start of a prompt.
pub const promptStart = status.promptStart;
/// Marks the end of the prompt and the start of what the user typed.
pub const promptEnd = status.promptEnd;
/// Marks the start of a command's output.
pub const commandStart = status.commandStart;
/// Marks the end of a command's output, with the status it exited on.
pub const commandEnd = status.commandEnd;

//=========================================================================
// Progress, OSC 9 ; 4.
//=========================================================================

/// What a program is telling the terminal about how far along it is.
pub const Progress = status.Progress;
/// Tells the terminal how far along the program is.
pub const progress = status.progress;

//=========================================================================
// Clipboard, OSC 52.
//=========================================================================

/// The selection an OSC 52 sequence addresses.
pub const Clipboard = clipboard.Clipboard;
/// Puts bytes on a selection, base64 encoded as it is written.
pub const clipboardWrite = clipboard.clipboardWrite;
/// Asks the terminal for the contents of a selection.
pub const clipboardRequest = clipboard.clipboardRequest;
/// A terminal's answer to `clipboardRequest`, still in base64.
pub const ClipboardReply = clipboard.ClipboardReply;
/// Reads a reply to `clipboardRequest`, or null.
pub const parseClipboardReply = clipboard.parseClipboardReply;
/// Decodes a reply's payload into a caller-owned buffer.
pub const decodeClipboard = clipboard.decodeClipboard;
/// `decodeClipboard`'s buffer is shorter than the decoded payload.
pub const DecodeClipboardError = clipboard.DecodeClipboardError;
/// The clipboard by MIME type, pictures and files included, with an answer to
/// every request: kitty's protocol, OSC 5522.
pub const typed_clipboard = @import("typed_clipboard.zig");

//=========================================================================
// Notifications.
//=========================================================================

/// Posts a desktop notification with a title and a body (OSC 777).
pub const notify = notifications.notify;
/// Posts a desktop notification with only a body (OSC 9).
pub const notify9 = notifications.notify9;
/// Notices with buttons that the terminal reports back on and that can be
/// replaced and taken back: kitty's protocol, OSC 99.
pub const notice = @import("notice.zig");
/// What the program is doing, which the terminal keeps: that it works, has
/// finished or waits for the user (OSC 7501).
pub const program_status = @import("program_status.zig");

//=========================================================================
// Modes.
//=========================================================================

/// Turns any DEC private mode on or off, named here or not.
pub const setMode = mode.setMode;
/// The alternate screen buffer (mode 1049).
pub const altScreen = mode.altScreen;
/// Bracketed paste (mode 2004).
pub const bracketedPaste = mode.bracketedPaste;
/// Synchronised output (mode 2026).
pub const syncOutput = mode.syncOutput;
/// Focus in and out reporting (mode 1004).
pub const focusEvents = mode.focusEvents;
/// Cursor visibility, DECTCEM (mode 25).
pub const cursorVisible = mode.cursorVisible;
/// Measuring text by grapheme cluster rather than codepoint (mode 2027).
pub const unicodeCore = mode.unicodeCore;
/// Resize reports on the input stream rather than by signal (mode 2048).
pub const inBandResize = mode.inBandResize;
/// The cursor right of a sixel image rather than below it (mode 8452).
pub const sixelCursorRight = mode.sixelCursorRight;
/// Windows console keys as sequences rather than as bytes (mode 9001).
pub const win32Input = mode.win32Input;
/// Auto-wrap at the last column, DECAWM (mode 7).
pub const autoWrap = mode.autoWrap;
/// Arrows, Home and End as `SS3` sequences, DECCKM (mode 1).
pub const applicationCursor = mode.applicationCursor;
/// Cursor positions counted from the scrolling region, DECOM (mode 6).
pub const originMode = mode.originMode;
/// Left and right margins, which `sideMargins` sets, DECLRMM (mode 69).
pub const leftRightMargins = mode.leftRightMargins;
/// Pastes announced by the types they have rather than typed as text
/// (mode 5522).
pub const pasteTypes = mode.pasteTypes;
/// Written characters push the rest of the row right, IRM.
pub const insertMode = mode.insertMode;
/// The numeric keypad's keys as sequences of their own, DECKPAM.
pub const applicationKeypad = mode.applicationKeypad;
/// How much `terminalReset` puts back.
pub const Reset = mode.Reset;
/// Puts the terminal's settings, or all of it, back to the start.
pub const terminalReset = mode.terminalReset;
/// Unasked reports when the terminal's palette turns light or dark
/// (mode 2031).
pub const colorScheme = mode.colorScheme;
/// Which mouse reports a program wants: one motion and one encoding.
pub const Mouse = mode.Mouse;
/// Puts the mouse in exactly the state a `Mouse` names, whatever was on.
pub const mouse = mode.mouse;
/// Turns mouse reporting off, every mode of both settings.
pub const mouseOff = mode.mouseOff;

//=========================================================================
// Keyboard and cursor.
//=========================================================================

/// The five flags of the kitty keyboard protocol.
pub const KittyFlags = mode.KittyFlags;
/// Pushes keyboard flags onto the terminal's mode stack.
pub const kittyKeyboardPush = mode.kittyKeyboardPush;
/// Pops one entry off the terminal's keyboard mode stack.
pub const kittyKeyboardPop = mode.kittyKeyboardPop;
/// Asks which keyboard flags are in effect.
pub const kittyKeyboardQuery = mode.kittyKeyboardQuery;
/// What `kittyKeyboardSet` does with the flags it is given.
pub const KittyFlagChange = mode.KittyFlagChange;
/// Changes the keyboard flags without touching the terminal's stack.
pub const kittyKeyboardSet = mode.kittyKeyboardSet;
/// One of the resources that decide whether a modified key is spelled as a
/// sequence, XTMODKEYS.
pub const ModifyKeys = mode.ModifyKeys;
/// Sets one of those resources, or puts it back as the terminal had it.
pub const modifyKeys = mode.modifyKeys;
/// Puts every one of those resources back as the terminal had it.
pub const modifyKeysReset = mode.modifyKeysReset;
/// Asks what one of those resources is set to.
pub const queryModifyKeys = mode.queryModifyKeys;
/// What a terminal says about one of those resources.
pub const ModifyKeysReport = device.ModifyKeysReport;
/// Reads a reply to `queryModifyKeys`, or null.
pub const parseModifyKeysReply = device.parseModifyKeysReply;
/// A cursor shape, in the numbering DECSCUSR uses.
pub const CursorShape = mode.CursorShape;
/// Sets the cursor shape, DECSCUSR.
pub const cursorShape = mode.cursorShape;
/// The shape the mouse pointer takes, named as CSS names it.
pub const PointerShape = mode.PointerShape;
/// Sets the pointer's shape (OSC 22).
pub const pointerShape = mode.pointerShape;
/// Puts the pointer back to the terminal's default shape.
pub const pointerShapeReset = mode.pointerShapeReset;

//=========================================================================
// Queries and replies.
//=========================================================================

/// Asks whether a DEC private mode is set, DECRQM.
pub const queryMode = query.queryMode;
/// Asks where the cursor is, CPR.
pub const requestCursorPosition = query.requestCursorPosition;
/// What a terminal says about a mode it was asked about.
pub const ModeState = query.ModeState;
/// A terminal's answer to `queryMode`.
pub const ModeReport = query.ModeReport;
/// Reads a DECRPM reply, or null.
pub const parseModeReply = query.parseModeReply;
/// Reads a cursor position report, or null.
pub const parseCursorPosition = query.parseCursorPosition;
/// Asks where the cursor is and which page it is on, DECXCPR.
pub const requestExtendedCursorPosition = query.requestExtendedCursorPosition;
/// A cursor position with the page it is on, counting from one.
pub const ExtendedCursorPosition = query.ExtendedCursorPosition;
/// Reads a DEC extended cursor position report, or null.
pub const parseExtendedCursorPosition = query.parseExtendedCursorPosition;
/// Which way round the terminal's palette is.
pub const ColorScheme = query.ColorScheme;
/// Asks which way round the terminal's palette is (`CSI ? 996 n`).
pub const queryColorScheme = query.queryColorScheme;
/// Reads a colour scheme report, or null.
pub const parseColorSchemeReply = query.parseColorSchemeReply;

//=========================================================================
// The startup probe.
//=========================================================================

/// The questions a program asks a terminal on startup, written in one call
/// with slow forwarded queries first and DA1 last.
pub const Probe = probing.Probe;
/// Whether a reply answers a particular question.
pub const probeMatches = probing.matches;
/// Which question of a probe an event from `KeyParser` answers.
pub const probeAnswered = probing.answered;

//=========================================================================
// Mouse reports.
//=========================================================================

/// A mouse button, numbered as the SGR protocol numbers it.
pub const Button = mouse_events.Button;
/// One mouse report.
pub const MouseEvent = mouse_events.MouseEvent;
/// Writes a mouse report in SGR form.
pub const encodeMouse = mouse_events.encodeMouse;
/// Reads an SGR mouse report, or null.
pub const parseMouse = mouse_events.parseMouse;
/// Reads the original X10 mouse report, or null.
pub const parseMouseX10 = mouse_events.parseMouseX10;
/// Reads the rxvt mouse report (mode 1015), or null.
pub const parseMouseRxvt = mouse_events.parseMouseRxvt;
/// The largest coordinate an X10 mouse report can carry.
pub const mouse_x10_max = mouse_events.x10_max;
/// Converts a pixel report into cells.
pub const toCells = mouse_events.toCells;
/// Where a report falls in the grid: the cell, and where inside it.
pub const CellPosition = mouse_events.CellPosition;
/// Converts a report into its cell and the position inside it, for a cell
/// size that need not be whole.
pub const toCellsAt = mouse_events.toCellsAt;

//=========================================================================
// Cursor and screen.
//=========================================================================

/// A cell, counting from one at the top-left. Read by `parseCursorPosition`
/// and written by `cursorTo`.
pub const Position = cursor.Position;
/// Moves the cursor to a row and a column, counting from one.
pub const cursorTo = cursor.cursorTo;
/// Moves the cursor up, stopping at the top of the screen or the region.
pub const cursorUp = cursor.cursorUp;
/// Moves the cursor down, stopping at the bottom; it does not scroll.
pub const cursorDown = cursor.cursorDown;
/// Moves the cursor right, stopping at the last column.
pub const cursorRight = cursor.cursorRight;
/// Moves the cursor left, stopping at column one.
pub const cursorLeft = cursor.cursorLeft;
/// Moves the cursor down and to column one.
pub const cursorNextLine = cursor.cursorNextLine;
/// Moves the cursor up and to column one.
pub const cursorPrevLine = cursor.cursorPrevLine;
/// Moves the cursor to a column in the row it is on.
pub const cursorColumn = cursor.cursorColumn;
/// Moves the cursor to a row in the column it is on.
pub const cursorRow = cursor.cursorRow;
/// Saves the cursor's position and attributes, DECSC.
pub const cursorSave = cursor.cursorSave;
/// Restores what `cursorSave` saved, DECRC.
pub const cursorRestore = cursor.cursorRestore;
/// How much of the cursor's row `clearLine` erases.
pub const ClearLine = cursor.ClearLine;
/// Erases part or all of the cursor's row.
pub const clearLine = cursor.clearLine;
/// How much of the screen `clearScreen` erases.
pub const ClearScreen = cursor.ClearScreen;
/// Erases part or all of the screen, or the scrollback.
pub const clearScreen = cursor.clearScreen;
/// Sets the rows scrolling is confined to, DECSTBM.
pub const scrollRegion = cursor.scrollRegion;
/// Puts the whole screen back as the scroll region.
pub const scrollRegionReset = cursor.scrollRegionReset;
/// Sets the columns scrolling is confined to, DECSLRM.
pub const sideMargins = cursor.sideMargins;
/// Moves the cursor right by tab stops, CHT.
pub const tabForward = cursor.tabForward;
/// Moves the cursor left by tab stops, CBT.
pub const tabBackward = cursor.tabBackward;
/// Puts a tab stop at the cursor's column, HTS.
pub const tabStopSet = cursor.tabStopSet;
/// Which tab stops `tabStopClear` takes away.
pub const TabStops = cursor.TabStops;
/// Takes one tab stop or all of them away, TBC.
pub const tabStopClear = cursor.tabStopClear;
/// Puts a tab stop at every eighth column again, DECST8C.
pub const tabStopsReset = cursor.tabStopsReset;
/// Scrolls the region up, bringing blank rows in at the bottom.
pub const scrollUp = cursor.scrollUp;
/// Scrolls the region down, bringing blank rows in at the top.
pub const scrollDown = cursor.scrollDown;
/// Opens blank rows at the cursor, pushing the rest of the region down.
pub const insertLines = cursor.insertLines;
/// Removes rows at the cursor, pulling the rest of the region up.
pub const deleteLines = cursor.deleteLines;
/// Opens blank cells at the cursor, pushing the rest of the row right.
pub const insertChars = cursor.insertChars;
/// Removes cells at the cursor, pulling the rest of the row left.
pub const deleteChars = cursor.deleteChars;
/// Erases cells from the cursor rightwards, without moving anything.
pub const eraseChars = cursor.eraseChars;
/// Repeats the last character written, REP.
pub const repeatChar = cursor.repeatChar;

//=========================================================================
// Text a person writes.
//=========================================================================

/// Where a text for a colour or a key was refused: what `Color.fromText`
/// and `Shortcut.fromText` say beside their error.
pub const TextPlace = texts.TextPlace;
/// A key with the modifiers to hold, and its text: `ctrl+c`, `shift+tab`.
pub const Shortcut = key_shortcut.Shortcut;

//=========================================================================
// Styles and colour, SGR.
//=========================================================================

/// The sixteen palette entries a terminal theme defines.
pub const Ansi = style.Ansi;
/// A colour given directly, eight bits a channel.
pub const Rgb = style.Rgb;
/// A colour, in the forms SGR can spell, and in the text a person writes.
pub const Color = style.Color;
/// What an entry of the 256-colour palette above the theme's sixteen looks
/// like on a terminal that has not redefined it.
pub const paletteRgb = style.paletteRgb;
/// Which underline a cell carries.
pub const Underline = style.Underline;
/// Whether a cell's glyphs are raised, lowered, or on the baseline.
pub const Script = style.Script;
/// Everything SGR can say about a cell, in one value.
pub const Style = style.Style;
/// Clears every attribute and both colours.
pub const resetStyle = style.resetStyle;
/// Writes a style, from a terminal at its default.
pub const setStyle = style.setStyle;
/// Writes only what differs between two styles.
pub const diffStyle = style.diffStyle;
/// Applies the parameters of one `CSI ... m` to a style: what `diffStyle`
/// wrote, read back.
pub const applySgr = style.applySgr;

//=========================================================================
// Reading sequences back.
//=========================================================================

/// A framed or copied byte count.
pub const ByteCount = framing.ByteCount;
/// One control sequence, `CSI ... final`, framed.
pub const Csi = framing.Csi;
/// Frames the control sequence at the front of a byte stream, or null when
/// it is not all there.
pub const parseCsi = framing.parseCsi;
/// One control string, `OSC`, `DCS`, `SOS`, `PM` or `APC` to its
/// terminator, framed.
pub const ControlString = framing.ControlString;
/// Frames the control string at the front of a byte stream, or null when it
/// is not all there.
pub const parseControlString = framing.parseControlString;
/// Strips control sequences and C1 controls from output that arrives a
/// piece at a time, keeping where it is inside a sequence between pieces.
pub const Stripper = stripping.Stripper;
/// Strips control sequences and C1 controls from a whole string into a
/// buffer, which may be the string itself.
pub const strip = stripping.strip;
/// `strip`'s buffer is shorter than the text it was given.
pub const StripError = stripping.StripError;

//=========================================================================
// Through a multiplexer.
//=========================================================================

/// A program between this one and the terminal that passes sequences on.
pub const Multiplexer = passing.Multiplexer;
/// A writer that wraps what the others write for the terminal outside tmux
/// or screen, one whole sequence at a time.
pub const Passthrough = passing.Passthrough;

//=========================================================================
// Lengths, counted without writing.
//=========================================================================

/// How many bytes a writer writes, given its arguments less the writer, for
/// a program choosing between ways of drawing the same thing: a renderer
/// weighing a relative cursor move against an absolute one, a repeat count
/// against the glyphs, an erase against the blanks.
///
/// Each of these runs the very body its writer spells with, into a counter
/// in place of a `*std.Io.Writer`, so a count is the exact length of what the
/// writer writes for those arguments -- not an estimate, and not a second
/// spelling to keep in step. A writer that checks its text counts it
/// unchecked: the length is of the write that succeeds.
pub const cost = struct {
    /// `diffStyle`: zero for equal styles, else the one sequence it writes.
    pub const diffStyle = style.cost.diffStyle;
    /// `setStyle`.
    pub const setStyle = style.cost.setStyle;
    /// `resetStyle`.
    pub const resetStyle = style.cost.resetStyle;

    /// `cursorTo`.
    pub const cursorTo = cursor.cost.cursorTo;
    /// `cursorUp`.
    pub const cursorUp = cursor.cost.cursorUp;
    /// `cursorDown`.
    pub const cursorDown = cursor.cost.cursorDown;
    /// `cursorRight`.
    pub const cursorRight = cursor.cost.cursorRight;
    /// `cursorLeft`.
    pub const cursorLeft = cursor.cost.cursorLeft;
    /// `cursorNextLine`.
    pub const cursorNextLine = cursor.cost.cursorNextLine;
    /// `cursorPrevLine`.
    pub const cursorPrevLine = cursor.cost.cursorPrevLine;
    /// `cursorColumn`.
    pub const cursorColumn = cursor.cost.cursorColumn;
    /// `cursorRow`.
    pub const cursorRow = cursor.cost.cursorRow;
    /// `cursorSave`.
    pub const cursorSave = cursor.cost.cursorSave;
    /// `cursorRestore`.
    pub const cursorRestore = cursor.cost.cursorRestore;
    /// `clearLine`.
    pub const clearLine = cursor.cost.clearLine;
    /// `clearScreen`.
    pub const clearScreen = cursor.cost.clearScreen;
    /// `scrollRegion`.
    pub const scrollRegion = cursor.cost.scrollRegion;
    /// `scrollRegionReset`.
    pub const scrollRegionReset = cursor.cost.scrollRegionReset;
    /// `sideMargins`.
    pub const sideMargins = cursor.cost.sideMargins;
    /// `tabForward`.
    pub const tabForward = cursor.cost.tabForward;
    /// `tabBackward`.
    pub const tabBackward = cursor.cost.tabBackward;
    /// `tabStopSet`.
    pub const tabStopSet = cursor.cost.tabStopSet;
    /// `tabStopClear`.
    pub const tabStopClear = cursor.cost.tabStopClear;
    /// `tabStopsReset`.
    pub const tabStopsReset = cursor.cost.tabStopsReset;
    /// `scrollUp`.
    pub const scrollUp = cursor.cost.scrollUp;
    /// `scrollDown`.
    pub const scrollDown = cursor.cost.scrollDown;
    /// `insertLines`.
    pub const insertLines = cursor.cost.insertLines;
    /// `deleteLines`.
    pub const deleteLines = cursor.cost.deleteLines;
    /// `insertChars`.
    pub const insertChars = cursor.cost.insertChars;
    /// `deleteChars`.
    pub const deleteChars = cursor.cost.deleteChars;
    /// `eraseChars`.
    pub const eraseChars = cursor.cost.eraseChars;
    /// `repeatChar`.
    pub const repeatChar = cursor.cost.repeatChar;

    /// `setMode`, and the `set` of each named mode given its `number`.
    pub const setMode = mode.cost.setMode;

    /// `hyperlinkStart`.
    pub const hyperlinkStart = osc.cost.hyperlinkStart;
    /// `hyperlinkEnd`.
    pub const hyperlinkEnd = osc.cost.hyperlinkEnd;
    /// `hyperlink`.
    pub const hyperlink = osc.cost.hyperlink;
    /// `textSize`.
    pub const textSize = osc.cost.textSize;

    /// `encodeKey`.
    pub const encodeKey = key_encode.cost;

    /// `sixel`: the header, every register and every band.
    pub const sixel = sixels.cost;
    /// `itermImage`.
    pub const itermImage = iterm.cost.itermImage;
    /// `itermImageMultipart`.
    pub const itermImageMultipart = iterm.cost.itermImageMultipart;
};

//=========================================================================
// Keyboard input.
//=========================================================================

/// A key, either the codepoint it stands for or the name it goes by.
pub const Key = key.Key;
/// Which modifiers were held.
pub const Modifiers = key.Modifiers;
/// Press, repeat or release.
pub const Kind = key.Kind;
/// One keypress, as a value that borrows nothing.
pub const KeyEvent = key.KeyEvent;
/// One thing that arrived on the terminal's input.
pub const Event = key.Event;
/// The terminal's answer to a question, read: what `Event.reply` carries.
/// `Reply.parse` reads one from a whole sequence a program framed itself.
pub const Reply = replies.Reply;
/// How big the terminal became, as an in-band resize report gives it.
pub const Resize = key.Resize;
/// A byte stream turned into events, over a buffer the caller owns.
pub const KeyParser = key.KeyParser;
/// The events one `KeyParser.feed` completes.
pub const Events = key.Events;
/// What the program reading keys asked the terminal for: the kitty flags,
/// modifyOtherKeys and the cursor, keypad and backspace modes.
pub const KeyEncoding = key_encode.KeyEncoding;
/// Writes the bytes a terminal sends for a key, the inverse of `KeyParser`.
pub const encodeKey = key_encode.encodeKey;

//=========================================================================
// The Windows console keyboard.
//=========================================================================

/// Console input records turned into keys, mouse reports and resizes: the
/// record types, declared here rather than imported, and the `Decoder` that
/// reads them.
pub const console = @import("win32.zig");

//=========================================================================
// Asking the terminal what it is.
//=========================================================================

/// Asks what the terminal is and what it implements, DA1.
pub const queryDeviceAttributes = device.queryDeviceAttributes;
/// A terminal's answer to `queryDeviceAttributes`.
pub const DeviceAttributes = device.DeviceAttributes;
/// Reads a DA1 reply, or null.
pub const parseDeviceAttributes = device.parseDeviceAttributes;
/// Asks for the terminal's identity and version, DA2.
pub const querySecondaryDeviceAttributes = device.querySecondaryDeviceAttributes;
/// A terminal's answer to `querySecondaryDeviceAttributes`.
pub const SecondaryDeviceAttributes = device.SecondaryDeviceAttributes;
/// Reads a DA2 reply, or null.
pub const parseSecondaryDeviceAttributes = device.parseSecondaryDeviceAttributes;
/// Asks the terminal to name itself in words, XTVERSION.
pub const queryVersion = device.queryVersion;
/// Reads an XTVERSION reply, or null.
pub const parseVersion = device.parseVersion;
/// Reads the reply to `kittyKeyboardQuery`, or null.
pub const parseKittyKeyboardReply = device.parseKittyKeyboardReply;
/// A terminal colour that is not part of the palette.
pub const ColorTarget = device.ColorTarget;
/// A colour with sixteen bits per channel, as OSC 10 and 11 carry it.
pub const Rgb16 = device.Rgb16;
/// Asks the terminal for one of its colours.
pub const queryColor = device.queryColor;
/// Sets one of the terminal's colours.
pub const setColor = device.setColor;
/// Puts one of the terminal's colours back to the user's.
pub const resetColor = device.resetColor;
/// What a terminal says about one of its colours.
pub const ColorReport = device.ColorReport;
/// Reads a reply to `queryColor`, or null.
pub const parseColorReply = device.parseColorReply;
/// How many entries the palette OSC 4 addresses has.
pub const palette_size = device.palette_size;
/// Asks the terminal for one palette entry (OSC 4).
pub const queryPaletteColor = device.queryPaletteColor;
/// Sets one palette entry.
pub const setPaletteColor = device.setPaletteColor;
/// Puts one palette entry back to the user's (OSC 104).
pub const resetPaletteColor = device.resetPaletteColor;
/// Puts every palette entry back to the user's.
pub const resetPalette = device.resetPalette;
/// What a terminal says about one palette entry.
pub const PaletteReport = device.PaletteReport;
/// Reads a reply to `queryPaletteColor`, or null.
pub const parsePaletteReply = device.parsePaletteReply;
/// Which size a program is asking the terminal for.
pub const SizeQuery = device.SizeQuery;
/// Asks the terminal how big something is, XTWINOPS.
pub const queryWindowSize = device.queryWindowSize;
/// Asks the terminal to resize its text area.
pub const resizeTextArea = device.resizeTextArea;
/// What a terminal says about one of its sizes.
pub const WindowSize = device.WindowSize;
/// Reads a window size report, or null.
pub const parseWindowSize = device.parseWindowSize;
/// Asks the terminal for one terminfo capability by name, XTGETTCAP.
pub const queryCapability = tcap.queryCapability;
/// Asks for several capabilities in one sequence.
pub const queryCapabilities = tcap.queryCapabilities;
/// One capability out of a reply, both halves still in hex.
pub const Capability = tcap.Capability;
/// A terminal's answer to `queryCapability`.
pub const CapabilityReply = tcap.CapabilityReply;
/// The capabilities one reply carries, one at a time.
pub const Capabilities = tcap.Capabilities;
/// Reads an XTGETTCAP reply, or null.
pub const parseCapabilityReply = tcap.parseCapabilityReply;

//=========================================================================
// The kitty graphics protocol.
//=========================================================================

/// The kitty graphics protocol: images, placements, animation and Unicode
/// placeholders written, and the terminal's response read.
pub const graphics = @import("graphics.zig");

//=========================================================================
// Sixel images and iTerm2 inline files.
//=========================================================================

/// The pixels of a sixel image: palette indices, or RGBA drawn in the
/// nearest palette colour.
pub const SixelPixels = sixels.SixelPixels;
/// What the terminal does with the pixels an image does not draw.
pub const SixelBackground = sixels.SixelBackground;
/// One sixel image: its size, pixels, palette and DECSIXEL parameters.
pub const Sixel = sixels.Sixel;
/// Writes an image as one sixel string, a band at a time.
pub const sixel = sixels.sixel;
/// The most colour registers one sixel image may define.
pub const sixel_palette_max = sixels.sixel_palette_max;
/// What `querySixelGraphics` asks about: the registers or the geometry.
pub const SixelGraphicsItem = sixels.SixelGraphicsItem;
/// Whether `querySixelGraphics` asks for the value in effect or the most.
pub const SixelGraphicsQuery = sixels.SixelGraphicsQuery;
/// Asks how many colour registers a sixel image may use, or how big it may
/// be, XTSMGRAPHICS.
pub const querySixelGraphics = sixels.querySixelGraphics;
/// A terminal's answer to `querySixelGraphics`.
pub const SixelGraphicsReport = sixels.SixelGraphicsReport;
/// Reads an XTSMGRAPHICS answer, or null.
pub const parseSixelGraphics = sixels.parseSixelGraphics;
/// How big to draw an iTerm2 inline image in one direction.
pub const ItermSize = iterm.ItermSize;
/// The keys that travel with an iTerm2 inline file.
pub const ItermFile = iterm.ItermFile;
/// Sends a file to draw inline in one `OSC 1337 ; File` sequence.
pub const itermImage = iterm.itermImage;
/// Sends a file to draw inline as `MultipartFile`, `FilePart`s and
/// `FileEnd`.
pub const itermImageMultipart = iterm.itermImageMultipart;
/// The file bytes one `FilePart` carries by default.
pub const iterm_part_bytes = iterm.iterm_part_bytes;

//=========================================================================
// The multiple cursors protocol.
//=========================================================================

/// The shape an extra cursor takes.
pub const ExtraCursorShape = multicursor.ExtraCursorShape;
/// A rectangle of cells, both corners included.
pub const CursorRect = multicursor.CursorRect;
/// Where a shape is being set: the main cursor, cells, or rectangles.
pub const CursorSpan = multicursor.CursorSpan;
/// Which half of the extra cursors' colour pair is being set.
pub const CursorColorTarget = multicursor.CursorColorTarget;
/// A colour for the extra cursors.
pub const CursorColor = multicursor.CursorColor;
/// Sets a shape on every cell the spans name.
pub const extraCursors = multicursor.extraCursors;
/// Takes every extra cursor off the screen.
pub const extraCursorsClear = multicursor.extraCursorsClear;
/// Sets one half of the extra cursors' colour pair.
pub const extraCursorColor = multicursor.extraCursorColor;
/// Asks whether the terminal implements the protocol at all.
pub const queryExtraCursorSupport = multicursor.queryExtraCursorSupport;
/// Asks what extra cursors are set now.
pub const queryExtraCursors = multicursor.queryExtraCursors;
/// Asks what colour pair the extra cursors are drawn in.
pub const queryExtraCursorColors = multicursor.queryExtraCursorColors;
/// What a terminal says it can do with extra cursors.
pub const ExtraCursorSupport = multicursor.ExtraCursorSupport;
/// Reads a support reply, or null.
pub const parseExtraCursorSupport = multicursor.parseExtraCursorSupport;
/// One extra cursor the terminal says is set.
pub const ExtraCursorAt = multicursor.ExtraCursorAt;
/// A terminal's answer to `queryExtraCursors`.
pub const ExtraCursorReport = multicursor.ExtraCursorReport;
/// The cursors one reply names, one at a time.
pub const ExtraCursors = multicursor.ExtraCursors;
/// Reads a set-cursors reply, or null.
pub const parseExtraCursors = multicursor.parseExtraCursors;
/// The colour pair a terminal says the extra cursors are drawn in.
pub const ExtraCursorColors = multicursor.ExtraCursorColors;
/// Reads a cursor colour reply, or null.
pub const parseExtraCursorColors = multicursor.parseExtraCursorColors;

test {
    _ = strings;
    _ = @import("base64.zig");
    _ = @import("testing/work_test.zig");
    _ = @import("clipboard.zig");
    _ = @import("cursor.zig");
    _ = @import("device.zig");
    _ = @import("framing.zig");
    _ = @import("graphics.zig");
    _ = @import("iterm.zig");
    _ = @import("key.zig");
    _ = @import("key/encode.zig");
    _ = @import("key/event.zig");
    _ = @import("key/shortcut.zig");
    _ = @import("metadata.zig");
    _ = @import("mode.zig");
    _ = @import("mouse.zig");
    _ = @import("multicursor.zig");
    _ = @import("notice.zig");
    _ = @import("program_status.zig");
    _ = @import("notify.zig");
    _ = @import("osc.zig");
    _ = @import("passthrough.zig");
    _ = @import("probe.zig");
    _ = @import("query.zig");
    _ = @import("reply.zig");
    _ = @import("seq.zig");
    _ = @import("sixel.zig");
    _ = @import("status.zig");
    _ = @import("strip.zig");
    _ = @import("style.zig");
    _ = @import("tcap.zig");
    _ = @import("text.zig");
    _ = @import("typed_clipboard.zig");
    _ = @import("utf8.zig");
    _ = @import("win32.zig");
}

test "each type a public field holds is named from morse's root" {
    try std.testing.expect(?KeyParser.Skipping == @FieldType(KeyParser, "skipping"));
    try std.testing.expect(Stripper.State == @FieldType(Stripper, "state"));
}

test "a frame's lengths, counted through cost, add up to what it writes" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const w = &out.writer;
    const heading: Style = .{ .bold = true, .fg = .rgb(255, 128, 1) };

    try syncOutput.set(w, true);
    try cursorTo(w, .{ .row = 12, .col = 40 });
    try setStyle(w, heading);
    try hyperlinkStart(w, "https://ziglang.org", "id=z");
    try textSize(w, .{ .scale = 2, .width = 1 }, "Z");
    try hyperlinkEnd(w);
    try diffStyle(w, heading, .{});
    try w.writeByte('-');
    try repeatChar(w, 79);
    try cursorColumn(w, 1);
    try eraseChars(w, 12);
    try clearLine(w, .to_end);
    try cursorRestore(w);
    try syncOutput.set(w, false);

    const counted = cost.setMode(syncOutput.number, true) +
        cost.cursorTo(.{ .row = 12, .col = 40 }) +
        cost.setStyle(heading) +
        cost.hyperlinkStart("https://ziglang.org", "id=z") +
        cost.textSize(.{ .scale = 2, .width = 1 }, "Z") +
        cost.hyperlinkEnd() +
        cost.diffStyle(heading, .{}) +
        1 +
        cost.repeatChar(79) +
        cost.cursorColumn(1) +
        cost.eraseChars(12) +
        cost.clearLine(.to_end) +
        cost.cursorRestore() +
        cost.setMode(syncOutput.number, false);
    try std.testing.expectEqual(out.written().len, counted);
}

test "a frame stripped is the text it wrote" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const w = &out.writer;
    try syncOutput.set(w, true);
    try cursorTo(w, .{ .row = 2, .col = 3 });
    try setStyle(w, .{ .bold = true, .fg = .rgb(1, 2, 3) });
    try w.writeAll("one ");
    try hyperlink(w, "two", "https://ziglang.org");
    try textSize(w, .{ .scale = 2 }, "three");
    try graphics.transmit(w, .{ .image = .{ .id = graphics.ImageId.fromRaw(9) } }, "\x00\x01\x02\x03");
    try w.writeAll(" four\n");
    try title(w, "five");
    try resetStyle(w);
    try syncOutput.set(w, false);

    // The text OSC 8 and OSC 66 carry inside them goes with the sequence;
    // the link's text sits between its two sequences and stays.
    var buffer: [512]u8 = undefined;
    try std.testing.expectEqualStrings("one two four\n", try strip(&buffer, out.written()));
}

test "the root module re-exports what the README promises" {

    // A name dropped from a module but left in the root is a compile error
    // here rather than a broken import in a consumer.
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    const w = &out.writer;

    try title(w, "t");
    try hyperlinkStart(w, "u", "id=a");
    try hyperlinkEnd(w);
    try hyperlink(w, "t", "u");
    try clipboardWrite(w, .clipboard, "x");
    try clipboardRequest(w, .primary);
    try notify(w, "t", "b");
    try promptStart(w);
    try promptEnd(w);
    try commandStart(w);
    try commandEnd(w, 0);
    try commandEnd(w, null);
    try progress(w, .{ .percent = 40 });
    try progress(w, .{ .failed = 40 });
    try progress(w, .indeterminate);
    try progress(w, .{ .warning = 40 });
    try progress(w, .none);
    try notify9(w, "b");
    try pasteTypes.set(w, true);
    try typed_clipboard.write(w, &.{.{ .type = "text/plain", .data = "x" }}, .{});
    try typed_clipboard.request(w, &.{"text/plain"}, .{});
    try typed_clipboard.requestTypes(w, .{});
    try std.testing.expect(typed_clipboard.parse("\x1b]5522;type=write:status=DONE\x07").?.status == .done);
    try program_status.report(w, .{ .state = .{ .working = 40 }, .id = "build", .message = "m" });
    try program_status.clear(w, null);
    try program_status.query(w);
    try std.testing.expect(program_status.parse("\x1b]7501;?\x07").?.states.contains(.done));
    try notice.show(w, .{ .id = "n", .title = "t" });
    try notice.close(w, "n");
    try notice.queryAlive(w, "q");
    try notice.query(w, "q");
    try std.testing.expect(notice.parse("\x1b]99;i=n:p=close;\x07").?.kind == .closed);
    try setMode(w, 1, true);
    try altScreen.set(w, true);
    try bracketedPaste.set(w, true);
    try syncOutput.set(w, true);
    try focusEvents.set(w, true);
    try cursorVisible.set(w, false);
    try mouse(w, .{ .motion = .press });
    try mouseOff(w);
    try kittyKeyboardPush(w, .{ .disambiguate_escape_codes = true });
    try kittyKeyboardPop(w);
    try kittyKeyboardQuery(w);
    try kittyKeyboardSet(w, .{ .report_all_keys_as_escape_codes = true }, .add);
    try modifyKeys(w, .other_keys, 2);
    try modifyKeys(w, .other_keys, null);
    try modifyKeysReset(w);
    try queryModifyKeys(w, .other_keys);
    try cursorShape(w, .bar);
    try pointerShape(w, .pointer);
    try pointerShapeReset(w);
    try unicodeCore.set(w, true);
    try queryMode(w, 2026);
    try requestCursorPosition(w);
    try requestExtendedCursorPosition(w);
    try encodeMouse(w, .{ .button = .left, .x = 1, .y = 1, .press = true });
    try encodeKey(w, .{ .key = .up }, .{});
    try sixel(w, .{ .width = 1, .height = 1, .pixels = .{ .indexed = &.{0} }, .palette = &.{.{ .r = 1, .g = 2, .b = 3 }} });
    try itermImage(w, .{}, "x");
    try querySixelGraphics(w, .color_registers, .current);
    try sixelCursorRight.set(w, true);
    try itermImageMultipart(w, .{}, "x", iterm_part_bytes);
    var stripper: Stripper = .{};
    try stripper.feed(w, "\x1b[1mx");
    try stripper.finish(w);
    var outside_buffer: [Passthrough.min_buffer]u8 = undefined;
    const nearest: Multiplexer = .tmux;
    var outside: Passthrough = .init(w, &.{nearest}, &outside_buffer);
    try clipboardWrite(&outside.writer, .clipboard, "x");
    try outside.writer.flush();

    try titlePush(w);
    try titlePop(w);
    try workingDirectory(w, "file://host/tmp");
    try inBandResize.set(w, true);
    try win32Input.set(w, true);
    try autoWrap.set(w, false);
    try queryWindowSize(w, .text_area_cells);
    try resizeTextArea(w, 24, 80);

    try cursorTo(w, .{ .row = 1, .col = 1 });
    try cursorUp(w, 1);
    try cursorDown(w, 1);
    try cursorRight(w, 1);
    try cursorLeft(w, 1);
    try cursorNextLine(w, 1);
    try cursorPrevLine(w, 1);
    try cursorColumn(w, 1);
    try cursorSave(w);
    try cursorRestore(w);
    try clearLine(w, .all);
    try clearScreen(w, .all);
    try scrollRegion(w, 1, 2);
    try scrollRegionReset(w);
    try leftRightMargins.set(w, true);
    try sideMargins(w, 1, 2);
    try tabForward(w, 1);
    try tabBackward(w, 1);
    try tabStopSet(w);
    const every_stop: TabStops = .all;
    try tabStopClear(w, every_stop);
    try tabStopsReset(w);
    try applicationCursor.set(w, false);
    try originMode.set(w, false);
    try insertMode(w, false);
    try applicationKeypad(w, false);
    const reset_kind: Reset = .soft;
    try terminalReset(w, reset_kind);
    try scrollUp(w, 1);
    try scrollDown(w, 1);
    try insertLines(w, 1);
    try deleteLines(w, 1);
    try cursorRow(w, 1);
    try insertChars(w, 1);
    try deleteChars(w, 1);
    try eraseChars(w, 1);

    try resetStyle(w);
    try setStyle(w, .{ .bold = true, .fg = .ansi(.red) });
    try diffStyle(w, .{ .bold = true }, .{ .italic = true });
    try std.testing.expectEqual(Rgb{ .r = 255, .g = 135, .b = 0 }, paletteRgb(208).?);
    var read_back: Style = .{};
    applySgr(&read_back, "1;73");
    try std.testing.expectEqual(Style{ .bold = true, .script = .superscript }, read_back);
    try std.testing.expectEqual(@as(u8, 'm'), parseCsi("\x1b[1m").?.final);
    try std.testing.expect(parseControlString("\x1b]8;;\x1b\\").?.terminated);

    // Every length in `cost` is named for a writer the root exports.
    inline for (@typeInfo(cost).@"struct".decl_names) |name| {
        if (!@hasDecl(Self, name)) @compileError("cost." ++ name ++ " has no writer");
    }

    try queryDeviceAttributes(w);
    try querySecondaryDeviceAttributes(w);
    try queryVersion(w);
    try queryColor(w, .background);
    try setColor(w, .foreground, .{ .r = 0, .g = 0, .b = 0 });
    try resetColor(w, .cursor);
    try queryPaletteColor(w, 1);
    try setPaletteColor(w, 1, .{ .r = 0, .g = 0, .b = 0 });
    try resetPaletteColor(w, 1);
    try resetPalette(w);
    try queryCapability(w, "Co");
    try queryCapabilities(w, &.{ "Co", "TN" });

    try iconName(w, "morse");
    try textSize(w, .{ .scale = 2 }, "big");
    try repeatChar(w, 3);
    try colorScheme.set(w, true);
    try queryColorScheme(w);

    try (Probe{ .graphics_id = try graphics.QueryImageId.fromRaw(1) }).write(w);
    try std.testing.expect(probeMatches("\x1b[?62;52;c", .device_attributes));
    try std.testing.expect(!probeMatches("\x1b[?62;52;c", .cursor_position));
    try std.testing.expect(Probe.Question.device_attributes == .device_attributes);

    try graphics.transmit(w, .{ .image = .{ .id = graphics.ImageId.fromRaw(1) }, .width = graphics.Pixels.fromRaw(1), .height = graphics.Pixels.fromRaw(1) }, "abc");
    try graphics.place(w, .{ .image = .{ .id = graphics.ImageId.fromRaw(1) }, .placement = .{ .z = -1 } });
    try graphics.delete(w, .{ .target = .{ .image = .{ .id = graphics.ImageId.fromRaw(1) } }, .free = true });
    try graphics.query(w, try graphics.QueryImageId.fromRaw(31));
    try graphics.transmitFrame(w, .{ .image = .{ .id = graphics.ImageId.fromRaw(1) }, .width = graphics.Pixels.fromRaw(1), .height = graphics.Pixels.fromRaw(1) }, "abc");
    try graphics.animate(w, .{ .image = .{ .id = graphics.ImageId.fromRaw(1) }, .state = .running });
    try graphics.compose(w, .{ .image = .{ .id = graphics.ImageId.fromRaw(1) }, .source = 1, .destination = 2 });
    try graphics.placeholderRow(w, .{ .id = graphics.ImageId.fromRaw(1), .row = 0, .columns = 1 });
    try graphics.placeholderCell(w, 0, 0, 0);

    try extraCursors(w, .main, &.{.{ .cells = &.{.{ .row = 1, .col = 1 }} }});
    try extraCursorsClear(w);
    try extraCursorColor(w, .cursor, .indexed(4));
    try queryExtraCursorSupport(w);
    try queryExtraCursors(w);
    try queryExtraCursorColors(w);

    try std.testing.expectEqual(Clipboard.clipboard, parseClipboardReply("\x1b]52;c;aGk=\x1b\\").?.target);
    try std.testing.expectEqual(ModeState.set, parseModeReply("\x1b[?2026;1$y").?.state);
    try std.testing.expectEqual(@as(u32, 12), parseCursorPosition("\x1b[12;40R").?.row);
    try std.testing.expectEqual(
        @as(u32, 1),
        parseExtendedCursorPosition("\x1b[?12;40;1R").?.page,
    );
    try std.testing.expectEqual(Button.left, parseMouse("\x1b[<0;1;1M").?.button);
    try std.testing.expectEqual(Button.left, parseMouseX10("\x1b[M\x20\x21\x21").?.button);
    try std.testing.expectEqual(Button.left, parseMouseRxvt("\x1b[32;33;33M").?.button);
    try std.testing.expectEqual(@as(u32, 223), @as(u32, mouse_x10_max));
    try std.testing.expectEqual(@as(u32, 1), toCells(.{
        .button = .left,
        .x = 4,
        .y = 4,
        .press = true,
        .pixels = true,
    }, 8, 16).x);
    try std.testing.expectEqualStrings("\u{e9}", KeyEvent.typed("\u{e9}", .{}).text());
    try std.testing.expectEqual(@as(u32, 80), toCellsAt(.{
        .button = .left,
        .x = 1001,
        .y = 4,
        .press = true,
        .pixels = true,
    }, 12.5, 16).col);

    var buffer: [8]u8 = undefined;
    const reply: ClipboardReply = parseClipboardReply("\x1b]52;c;aGk=\x1b\\").?;
    try std.testing.expectEqualStrings("hi", try decodeClipboard(reply, &buffer));

    try std.testing.expectEqual(@as(u16, 62), parseDeviceAttributes("\x1b[?62;22c").?.class);
    try std.testing.expectEqual(
        @as(u32, 4000),
        parseSecondaryDeviceAttributes("\x1b[>1;4000;29c").?.version,
    );
    try std.testing.expectEqualStrings("xterm(390)", parseVersion("\x1bP>|xterm(390)\x1b\\").?);
    try std.testing.expect(parseKittyKeyboardReply("\x1b[?1u").?.disambiguate_escape_codes);
    const modifiers_report: ModifyKeysReport = parseModifyKeysReply("\x1b[>4;2m").?;
    try std.testing.expectEqual(ModifyKeys.other_keys, modifiers_report.resource);
    try std.testing.expectEqual(@as(u8, 2), modifiers_report.value);
    try std.testing.expectEqual(KittyFlagChange.add, KittyFlagChange.add);
    try std.testing.expectEqual(ColorTarget.background, parseColorReply(
        "\x1b]11;rgb:0000/0000/0000\x1b\\",
    ).?.target);
    try std.testing.expect(graphics.parse("\x1b_Gi=31;OK\x1b\\").?.ok());
    const entry: PaletteReport = parsePaletteReply("\x1b]4;9;rgb:ffff/0000/0000\x1b\\").?;
    try std.testing.expectEqual(@as(u8, 9), entry.index);
    try std.testing.expectEqual(@as(u16, 0xffff), entry.color.r);
    try std.testing.expectEqual(@as(u16, 256), palette_size);
    try std.testing.expectEqual(
        WindowSize.What.text_area_cells,
        parseWindowSize("\x1b[8;24;80t").?.what,
    );
    try std.testing.expectEqual(@as(u32, 256), parseSixelGraphics("\x1b[?1;0;256S").?.value);
    try std.testing.expectEqual(SizeQuery.cell_pixels, SizeQuery.cell_pixels);

    const caps: CapabilityReply = parseCapabilityReply("\x1bP1+r436f=323536\x1b\\").?;
    var entries: Capabilities = caps.iterator();
    const cap: Capability = entries.next().?;
    var cap_text: [8]u8 = undefined;
    try std.testing.expect(caps.known);
    try std.testing.expectEqualStrings("Co", try cap.decodeName(&cap_text));
    try std.testing.expectEqualStrings("256", try cap.decodeValue(&cap_text));
    try std.testing.expectEqual(@as(usize, 2), cap.nameLen());
    try std.testing.expectEqual(@as(usize, 3), cap.valueLen());

    try std.testing.expectEqual(ColorScheme.dark, parseColorSchemeReply("\x1b[?997;1n").?);
    try std.testing.expect(parseExtraCursorSupport("\x1b[>1;29 q").?.block);
    const set_cursors: ExtraCursorReport = parseExtraCursors("\x1b[>100;1:2:7:1 q").?;
    var cursor_list: ExtraCursors = set_cursors.iterator();
    const at: ExtraCursorAt = cursor_list.next().?;
    try std.testing.expectEqual(ExtraCursorShape.block, at.shape);
    try std.testing.expectEqual(Position{ .row = 7, .col = 1 }, at.where.cell);
    const pair: ExtraCursorColors = parseExtraCursorColors("\x1b[>101;30:0;40:1 q").?;
    try std.testing.expectEqual(CursorColor.unset, pair.text);
    try std.testing.expectEqual(CursorColor.Space.special, pair.cursor.space);

    const span: CursorSpan = .main_cursor;
    const box: CursorRect = .{ .top = 1, .left = 1, .bottom = 2, .right = 2 };
    const which: CursorColorTarget = .text;
    try std.testing.expect(span == .main_cursor and box.top == 1 and which == .text);

    const image: graphics.Image = .{ .id = graphics.ImageId.fromRaw(1) };
    const animation_image: graphics.AnimationImage = .{ .id = graphics.ImageId.fromRaw(1) };
    const area: graphics.Rect = .{ .width = graphics.Pixels.fromRaw(4), .height = graphics.Pixels.fromRaw(4) };
    const how: graphics.Action = .store;
    const shown: graphics.Placement = .{ .z = -1 };
    const sending: graphics.Transmit = .{ .format = .png, .medium = .file, .quiet = .silent };
    const showing: graphics.Place = .{ .image = image, .placement = shown };
    const removing: graphics.Delete = .{ .target = .all };
    const gone: graphics.DeleteTarget = .at_cursor;
    const grid: graphics.Placeholder = .{ .id = graphics.ImageId.fromRaw(1), .row = 0, .columns = 1 };
    try std.testing.expect(image == .id and area.width == graphics.Pixels.fromRaw(4) and how == .store);
    try std.testing.expect(sending.format == .png and showing.placement.z == -1);
    try std.testing.expect(removing.target == .all and gone == .at_cursor);
    try std.testing.expect(grid.columns == 1 and graphics.placeholder == 0x10EEEE);
    try std.testing.expectEqual(@as(usize, 4096), graphics.chunk_base64_max);
    try std.testing.expectEqual(@as(usize, 3072), graphics.chunk_bytes);
    try std.testing.expectEqual(@as(u16, 297), graphics.placeholder_max);
    try std.testing.expectEqual(graphics.Format.rgba, graphics.Format.rgba);
    try std.testing.expectEqual(graphics.Medium.direct, graphics.Medium.direct);
    try std.testing.expectEqual(graphics.Quiet.answers, graphics.Quiet.answers);

    const frame: graphics.Frame = .{ .image = animation_image, .edit = 2, .gap = graphics.Gap.fromRaw(40) };
    const playing: graphics.Animate = .{ .image = animation_image, .state = .running, .loops = 1 };
    const copying: graphics.Compose = .{ .image = animation_image, .source = 1, .destination = 2 };
    const canvas: graphics.Color = .{ .r = 0xff, .a = 0xff };
    try std.testing.expect(frame.edit == 2 and frame.gap == graphics.Gap.fromRaw(40));
    try std.testing.expect(playing.state == graphics.AnimationState.running and playing.loops == 1);
    try std.testing.expect(copying.compose == graphics.Blend.blend);
    try std.testing.expectEqual(@as(u32, 4278190335), canvas.rgba());

    const scaled: TextSize = .{ .scale = 2, .vertical = .center, .horizontal = .right };
    try std.testing.expect(scaled.vertical == VerticalAlign.center);
    try std.testing.expect(scaled.horizontal == HorizontalAlign.right);
    try std.testing.expectEqual(@as(usize, 4096), text_size_max);

    const raised: Script = .superscript;
    try std.testing.expect(raised == .superscript);

    const grew: Resize = .{ .rows = 24, .cols = 80 };
    try std.testing.expect(grew.rows == 24 and grew.xpixels == 0);

    var keys: [KeyParser.min_buffer]u8 = undefined;
    var parser: KeyParser = .init(&keys);
    parser.report_key_up = false;
    var events: Events = parser.feed("\x1b[97;5u");
    const event: Event = events.next().?;
    try std.testing.expectEqual(Key{ .char = 'a' }, event.key.key);
    try std.testing.expectEqual(Kind.press, event.key.kind);
    try std.testing.expect(event.key.mods.ctrl);
    try std.testing.expectEqual(@as(usize, 0), parser.pending().len);

    const record: console.Record = .{ .key = .{
        .key_down = true,
        .virtual_key_code = 0x25,
        .control_key_state = console.ControlKeyState.shift,
    } };
    var records: console.Decoder = .{};
    var from_key: console.Events = records.feed(record);
    const pressed_key: console.Event = from_key.next().?;
    try std.testing.expectEqual(Key.left, pressed_key.key.key);
    try std.testing.expect(pressed_key.key.mods.shift);
    try std.testing.expectEqual(@as(?console.Event, null), from_key.next());

    const moved: console.MouseRecord = .{ .x = 3, .y = 4, .button_state = 1 };
    const sized: console.SizeRecord = .{ .cols = 80, .rows = 24 };
    var from_mouse = records.feed(.{ .mouse = moved });
    var from_size = records.feed(.{ .window_buffer_size = sized });
    var from_other = records.feed(.other);
    try std.testing.expectEqual(@as(u32, 4), from_mouse.next().?.mouse.x);
    try std.testing.expectEqual(@as(u32, 24), from_size.next().?.resize.rows);
    try std.testing.expectEqual(@as(?console.Event, null), from_other.next());
    try std.testing.expectEqual(@as(?console.Event, null), records.flush());
    records.reset();

    var console_state: console.State = .{};
    const half: console.Key = console_state.decode(0, 0xd83d, 0, true);
    try std.testing.expect(half == .held);
    try std.testing.expectEqual(
        Key{ .char = 0x1f642 },
        console_state.decode(0, 0xde42, 0, true).key.key,
    );

    const erase: ClearLine = .all;
    const wipe: ClearScreen = .scrollback;
    try std.testing.expect(erase == .all and wipe == .scrollback);

    const colour: Color = .rgb(1, 2, 3);
    const named: Color = .ansi(.bright_blue);
    const cube: Color = .palette(196);
    const solid: Rgb = .{ .r = 255, .g = 0, .b = 0 };
    const line: Underline = .curly;
    const shade: Ansi = .bright_blue;
    const attrs: Style = .{ .overline = true };
    try std.testing.expect(colour.kind == .rgb and line == .curly and shade == .bright_blue);
    try std.testing.expectEqual(Rgb{ .r = 1, .g = 2, .b = 3 }, colour.toRgb());
    try std.testing.expectEqual(Ansi.bright_blue, named.toAnsi());
    try std.testing.expectEqual(@as(u8, 196), cube.index());
    try std.testing.expect(Color.default.kind == .default);
    try std.testing.expect(!attrs.bold and attrs.overline and solid.r == 255);
    var place: TextPlace = .{};
    try std.testing.expectError(error.UnknownColor, Color.fromText("mauve", &place));
    try std.testing.expectEqualStrings("mauve", place.of("mauve"));
    const quit: Shortcut = .literal("ctrl+q");
    try std.testing.expect((KeyEvent{ .key = .{ .char = 'q' }, .mods = .{ .ctrl = true } }).matches(quit.key, quit.mods));

    const wide: Rgb16 = .{ .r = 0xffff, .g = 0, .b = 0 };
    const da: DeviceAttributes = .{ .class = 1 };
    const da2: SecondaryDeviceAttributes = .{ .terminal_type = 0, .version = 0 };
    const colours: ColorReport = .{ .target = .cursor, .color = wide };
    const acknowledged: graphics.Response = .{ .message = "OK" };
    try std.testing.expectEqual(@as(u8, 255), wide.to8().r);
    try std.testing.expect(da.class == 1 and da2.version == 0);
    try std.testing.expect(colours.target == .cursor and acknowledged.ok());

    const done: Progress = .{ .percent = 100 };
    try std.testing.expect(done == .percent and done.percent == 100);

    const pressed: KeyEvent = .{ .key = .escape };
    const mods: Modifiers = .{};
    try std.testing.expect(pressed.key == .escape and !mods.any());

    const shape: CursorShape = .block;
    const hand: PointerShape = .not_allowed;
    const flags: KittyFlags = .{};
    const modes: Mouse = .{ .motion = .drag };
    const report: ModeReport = .{ .mode = 1, .state = .set };
    const position: Position = .{ .row = 1, .col = 1 };
    const paged: ExtendedCursorPosition = .{ .row = 1, .col = 1, .page = 1 };
    const ev: MouseEvent = .{ .button = .left, .x = 1, .y = 1, .press = true };
    try std.testing.expect(shape == .block and flags.bits() == 0 and modes.encoding == .sgr);
    try std.testing.expectEqualStrings("not-allowed", hand.name());
    try std.testing.expect(report.mode == 1 and position.row == 1 and ev.x == 1);
    try std.testing.expect(paged.page == 1);
}
