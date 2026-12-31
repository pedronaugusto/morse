# morse

morse writes terminal control sequences and decodes terminal input in Zig. Typed writers
and parsers cover screen commands, keys, mouse reports and query replies, including
input split across reads.

## Install

Requires Zig 0.17.1. Fetch with
`zig fetch --save "git+https://github.com/pedronaugusto/morse#v0.11.0"`, then obtain the
`morse` module through `b.dependency` and add it to your executable's imports. Forward
your target and optimize settings.

## Stability

morse is 0.x and tracks Zig 0.17.x. A breaking change comes only in a minor release
(0.8 to 0.9), with a CHANGELOG entry saying what changed and what to write instead; a
patch release never breaks.

## Usage

[examples/quickstart.zig](examples/quickstart.zig)

<!-- BEGIN GENERATED zig build docs -- usage -->
```zig
const std = @import("std");
const morse = @import("morse");

var output: [128]u8 = undefined;
var writer: std.Io.Writer = .fixed(&output);
const heading: morse.Style = .{ .bold = true, .fg = .ansi(.cyan) };
const body: morse.Style = .{ .fg = .ansi(.cyan) };

try morse.cursorTo(&writer, .{ .row = 1, .col = 1 });
try morse.setStyle(&writer, heading);
try writer.writeAll("morse");
try morse.diffStyle(&writer, heading, body);
try writer.writeAll(" terminal sequences");
try morse.resetStyle(&writer);

var input: [128]u8 = undefined;
var parser: morse.KeyParser = .init(&input);
var events = parser.feed("\x1b[97;");
if (events.next() != null) return error.IncompleteKey;

events = parser.feed("5u\x1b[<0;40;12M");
const key = (events.next() orelse return error.MissingKey).key;
const mouse = (events.next() orelse return error.MissingMouse).mouse;
```
<!-- END GENERATED -->

### Colours and keys in a configuration

```zig
const accent = try morse.Color.parse("#ff8800"); // or "bright_red", "208", "default"
try morse.setStyle(w, .{ .fg = accent });

const save = try morse.Shortcut.parse("Ctrl+S"); // or "shift+tab", "f5", "super+left_shift"
if (event.key.matches(save.key, save.mods)) try document.save();
try w.print("{f} saves", .{save}); // ctrl+s saves
```

`Color.fromText` and `Shortcut.fromText` also give the place of a mistake. Every value
written is read back as the same value.

### A notice with buttons

```zig
try morse.notice.show(w, .{
    .id = "build",
    .title = "The build failed",
    .buttons = &.{ "Show the log", "Again" },
    .report_click = true,
});
```

The terminal answers on the input stream, and `KeyParser` hands it over as a `Reply`:

```zig
.notice => |report| switch (report.kind) {
    .activated => |button| try pressed(report.id(), button), // null for the notice itself
    else => {},
},
```

A later notice with the same `id` replaces it, and `notice.close` takes it back.

### What the program is doing

```zig
try morse.program_status.report(w, .{ .state = .{ .working = 40 }, .app = "deploy", .message = "Pushing the image" });
try morse.program_status.report(w, .{
    .state = .{ .blocked = .{ .need = .permission } },
    .app = "deploy",
    .message = "Deploy to production?",
});
```

A terminal that knows OSC 7501 keeps the last report, and shows on a tab or in a list of
sessions which program works, waits for the user or has finished. Each report replaces
the one before it whole; one with an `id` is about a piece of the work, `deploy/eu-west`.
`Probe` asks for it, and the answer is `Reply.program_status`.

### The clipboard by type

```zig
try morse.typed_clipboard.write(w, &.{
    .{ .type = "image/png", .data = png },
    .{ .type = "text/plain", .data = path },
}, .{});
try morse.typed_clipboard.request(w, &.{"image/png"}, .{});
```

The answers arrive as `Reply.typed_clipboard`, a packet at a time:

```zig
.typed_clipboard => |report| switch (report.status) {
    .data => try contents.appendSlice(gpa, try decoder.decode(report.data(), &buffer)),
    .done => try finished(),
    .ok => {},
    else => |why| try refused(why),
},
```

Give `KeyParser` a buffer of `typed_clipboard.parser_buffer_len` bytes to hold them.
`clipboardWrite` and `clipboardRequest` stay the way to a terminal that knows only text.

### Inside tmux or screen

```zig
var buffer: [4352]u8 = undefined;
var outside: morse.Passthrough = .init(w, &.{.tmux}, &buffer);
try morse.clipboardWrite(&outside.writer, .clipboard, "copied");
try outside.writer.flush();
```

A multiplexer keeps the sequences it does not know. `Passthrough` wraps them so that it
hands them on to the terminal it runs in; tmux does so with `allow-passthrough` on.
Text and anything else that is no whole sequence is refused, and through screen, which
keeps one byte of each character, so is a sequence that is not all ASCII.


## Design

The library uses `std` and aegis and allocates no storage of its own. The conformance build
under `conformance/` pins a Ghostty emulator in a manifest of its own to check terminal
behaviour; morse's manifest does not name it, so no build of a program on morse fetches
or compiles it. Writers take a `*std.Io.Writer` and leave flushing to the caller.
Parsers borrow their input; `KeyParser` retains incomplete sequences in a caller-owned
buffer. Drain each `Events` iterator before feeding more bytes, and consume borrowed
event data before the next iterator step, feed or flush.
Key events own their text; retained sequence bytes keep split input intact and borrowed
replies independent of the read buffer.

`Style` describes SGR attributes and colours. `setStyle` writes from the terminal's
default state; `diffStyle` writes the changes between two known styles. `Color.fit`
and `Style.fit` turn colours into the nearest a terminal with 256 colours, sixteen or
none can show; the caller says which it has. Cursor and erase
commands use typed parameters: `cursorTo` takes a `Position`, the row and column
`parseCursorPosition` returns. `cost` counts what the style, cursor, erase, repeat, mode,
hyperlink, text-size, key, sixel and iTerm2 writers would write, through
the code that writes it.
`applySgr` reads a style change back into a `Style`, `parseHyperlink` and
`parseTextSize` read the bodies of OSC 8 and OSC 66, and `parseCsi` and
`parseControlString` frame sequences, for a program that reads what was written.
`strip` and `Stripper` take the sequences and C1 controls out of output on
the same framers, whole or a read at a time, keeping C0 controls.
Text-bearing control sequences reject C0 and C1 controls and DEL before writing; `printable`
explicitly strips them into a supplied buffer.

`KeyParser` frames legacy and kitty keys, win32 input sequences, paste, focus, resize,
mouse reports and replies in one stream. An unknown framed sequence becomes
`Event.unhandled`. A lone ESC, or an ESC and the byte that introduces a sequence, stays
undecided until more input or `flush`, and `undecided` says when it is; the application
decides when to settle it. Whole-sequence parsers return null for unrecognized or
malformed input.

`encodeKey` goes the other way, for a program that stands where a terminal
stands: it writes a `KeyEvent` as the bytes a terminal sends for it, given
the kitty flags, `modifyOtherKeys` and cursor, keypad and backspace modes
in a `KeyEncoding`. The kitty encoding follows kitty's encoder and the
legacy one xterm's as ghostty writes it; the conformance step compares
both with ghostty's encoder and names where kitty and ghostty differ. With
every kitty flag set, `KeyParser` reads back what `encodeKey` wrote as the
key it was written from.

`console.Decoder` accepts Windows console records without reading a console handle. It
maintains keyboard and mouse state, including held Ctrl records and UTF-16 surrogate
pairs. Release events are available when the input protocol reports them.

`graphics` holds the kitty graphics protocol: image transmission, placement and
deletion, animation, Unicode placeholders and the terminal's response.
`sixel` writes an image as a sixel string from palette indices or RGBA and
a caller's palette of up to 256 colours, a band at a time from a fixed block
of stack; `itermImage` and `itermImageMultipart` send a file as iTerm2's
`OSC 1337` inline image, whole or in pieces. Both are bytes only: choosing
a palette, decoding and scaling are the caller's. `querySixelGraphics`
asks how many colour registers a sixel image may use and how big it may be
(XTSMGRAPHICS), `parseSixelGraphics` reads the answer, and
`sixelCursorRight` is mode 8452, which leaves the cursor beside an image
rather than below it; `Probe` asks all three. Clipboard and
capability replies borrow their encoded payloads and decode into supplied buffers.
`Probe` writes startup questions, including the colour count `Co`; `probeAnswered` routes replies to those questions. The
caller supplies deadlines because a terminal need not answer.

## Scope

- It does not open or read a terminal, set raw mode or install signal handlers.
- It does not hold a screen grid, lay out text or measure grapheme widths.
- It does not provide widgets or an event loop.
- It does not track image placement or assign image identifiers.
- It does not decode or scale an image, or choose a palette for one.
- It does not maintain a terminal capability database.

<!-- performance: quiet pass -->

## Built with

- [Zig](https://ziglang.org) 0.17.1 and its standard library.
- [aegis](https://github.com/pedronaugusto/aegis), for units, checked integers and
  assertions: the one package the module imports. The module links nothing.
- [bay](https://github.com/pedronaugusto/bay) runs morse's development.
  [shakedown](https://github.com/pedronaugusto/shakedown) (test support and
  benchmark measurement) and [preflight](https://github.com/pedronaugusto/preflight)
  (the source checks, the tests and CI) are dev dependencies through bay, which a
  project that depends on morse never sees.
- [Ghostty](https://github.com/ghostty-org/ghostty)'s `libghostty-vt` is the
  emulator the conformance build writes to, named only in `conformance/build.zig.zon`.

## Testing

Local build scripts clear `.zig-cache/{o,h,z,tmp}` above the measured cap through preflight; run `bay cache` before direct Zig builds (only a rebuild is lost).

`bay test` runs `bay lint` first, then the unit suite and both examples, in
Debug by default; `-Dci-lint=false` leaves glint out of the lint step. Tests check writer bytes,
malformed input, split framing, console records and parser round trips.
`bay examples` runs the examples separately; `bay check` compiles the tests
and examples without running them. `bay check-consumer`, part of lint, builds a
project that depends on morse with no packages fetched.

`bay bench` measures the workloads in `bench/` in ReleaseFast through
`shakedown.bench`, emitting JSON lines with samples, best, median, p99, throughput
and build provenance. `bay bench-build` compiles them without running them.
Local `bay test` smoke-runs every row once with small inputs; hosted CI
compiles the benchmarks and leaves timings to manual runs. Byte counts and buffer
bounds remain unit tests. Timing results have no pass/fail ceilings.

The executable accepts `--row <prefix>` and `--smoke`. Units name the work
performed: calls, moves, images or bytes; sample values are always nanoseconds per
unit. A smoke image is 32×32 RGBA; a measured image is 512×512. The parser rows
cover two input streams, three buffer sizes and four read sizes.

`bay bench-ab -- --base <commit> --program budgets --row <prefix> --pairs 5`
runs the two revisions in turn and compares them with shakedown. Both must have
`bench-build` and select rows by name.

[CI](.github/workflows/ci.yml) runs in tiers. A pull request, a push to a `land/`
branch and a weekly run on `main` take the `ci` tier: the source checks on Ubuntu, the
Debug suite on Ubuntu, macOS and Windows, and the conformance build under `conformance/`
(`bay conformance` locally) on Ubuntu and macOS. A push that changes only documentation
runs nothing.

The release tier runs before a tag: the source checks, the suite in Debug on Ubuntu, in
ReleaseSafe on all three and in ReleaseFast on Ubuntu, and `bay hardened`, the suite with
safety on and `std.testing.allocator` on shakedown's quarantine. It compiles the tests and
examples for `x86_64-linux-gnu`, `aarch64-linux-gnu`, `x86_64-windows-gnu`,
`aarch64-windows-gnu`, `x86_64-macos` and `aarch64-macos`.

A nightly run adds arm64 Linux and Windows, riscv64 Linux under QEMU, x86_64 FreeBSD in
a virtual machine, coverage, the suite under ThreadSanitizer (`bay hardened-tsan`) and the
properties under Zig's fuzzer (`bay hardened-fuzz`).

## Licence

MIT. See [LICENSE](LICENSE).
