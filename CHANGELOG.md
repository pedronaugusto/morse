# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project
adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.12.0] - 2026-12-31

### Breaking

- `Reply` has one member more, `Reply.program_status`, and so has its tag; `Probe.Question` has
  `Probe.Question.program_status`. A `switch` over either needs a prong for it or an `else`.

### Added

- `program_status`, the Program Status Protocol (OSC 7501): `program_status.report` says that the program, or a piece of
  its work, is idle, working, done, blocked or failed, with a name, a label, a message and how far along it is;
  `program_status.clear` takes reports back, and `program_status.query` asks for the protocol. The answer is
  `Reply.program_status`, or is read with `program_status.parse`, and `Probe.program_status` asks for it among the
  startup questions.

### Changed

- Developed on preflight 0.28.0.

### Fixed

- `encodeKey` writes nothing for alt with a `Key.char` that is no character, half of a surrogate pair or a number past
  Unicode. It wrote a lone `ESC`, which a program reads as the escape key.

## [0.11.0] - 2026-12-29

### Breaking

- **`Reply` has two members more**, `notice` and `typed_clipboard`, and so has its tag, `std.meta.Tag(Reply)`; it is
  also reached as `Event.reply`. A `switch` over a `Reply` needs a prong for each or an `else`. The answers they hold,
  OSC 99 and OSC 5522, were `Event.unhandled` before.

### Added

- `Color` as text: `Color.parse` reads `#ff8800`, `#f80`, `rgb:ff/88/00`, `208`, `colour208`, `red`, `bright_red` and
  `default`, and `{f}` writes the one spelling that is read back as the same colour. `Color.fromText` says where a
  refused text is wrong, in a `TextPlace`; `Color.literal` reads one at compile time; `Color.text_form` and
  `Color.max_text_len` are there for data formats and buffers.
- `Shortcut`, a `Key` with its `Modifiers`, as text: `ctrl+c`, `shift+tab`, `f5`, `super+left_shift`. Every key and
  modifier the kitty keyboard protocol names has a name, and what `{f}` writes `Shortcut.parse` reads back as the same
  value. It has the `fromText`, `literal`, `text_form` and `max_text_len` that `Color` has, and `Shortcut.of` takes one
  from a `KeyEvent`.
- `Passthrough`, a `std.Io.Writer` that sends what any writer of this package writes to the terminal outside tmux or
  GNU screen, one inside the other included. A sequence is held in the caller's buffer until it is whole; anything that
  is no whole sequence, or through screen not all ASCII, is refused and nothing of it goes out. `Multiplexer` names the
  two.
- Settings of the screen: tab stops (`tabStopSet`, `tabStopClear`, `tabStopsReset`) and moves by them (`tabForward`,
  `tabBackward`), the side margins (`sideMargins` with the mode `leftRightMargins`), `originMode`, `applicationCursor`,
  `insertMode`, `applicationKeypad`, and `terminalReset`, soft or full. Those of `cursor.zig` have their `cost`.
- `notice`, kitty's desktop notifications (OSC 99): `notice.show` with title, body, buttons, icon, urgency and expiry,
  `notice.close`, `notice.queryAlive` and `notice.query`. What the user did with one arrives as `Reply.notice`, or is
  read by `notice.parse`.
- `typed_clipboard`, kitty's clipboard protocol (OSC 5522): `typed_clipboard.write` puts one thing on the clipboard in
  several MIME types, `typed_clipboard.request` and `requestTypes` read it, and each answer arrives as
  `Reply.typed_clipboard`. `typed_clipboard.Decoder` decodes the data a packet at a time. The mode `pasteTypes`
  announces a paste by its types.

### Changed

- Requires Zig 0.17.1 (`minimum_zig_version`).
- Pins aegis 0.7.0.

## [0.10.0] - 2026-12-25

### Breaking

- **`checkText` and the writers that take text refuse C1 controls**, U+0080 to U+009F in UTF-8 and as a lone byte, as
  they do C0 controls and DEL, and `printable` strips them: a terminal that reads C1 ends the string at one. Text in
  which such a byte is part of another codepoint is unchanged. A codepoint the end of the text cuts is none, so a
  title cut inside a character may be refused: cut at a codepoint.
- **`ClipboardReply.target` is optional**, null for a reply that names no selection. tmux answers that way, and
  `parseClipboardReply` and `KeyParser` read it.
- **A `Csi` may hold C0 controls**, where a terminal goes on with a sequence past one: they stay in `params` and
  `intermediates`, `param` reads past them, `controls` gives them in order, and `body` is all of what the sequence
  carries. `applySgr` reads past them too. `parseCsi` returns null for a sequence that has not ended behind one, where
  it called the sequence abandoned.
- **The Windows console names are in `morse.console`**, without the prefix the namespace says: `ConsoleKeyRecord` is
  `console.KeyRecord`, `ConsoleMouseRecord` `console.MouseRecord`, `ConsoleSizeRecord` `console.SizeRecord`,
  `ConsoleRecord` `console.Record`, `ConsoleEvent` `console.Event`, `ConsoleEvents` `console.Events`, `ConsoleDecoder`
  `console.Decoder`, `ConsoleState` `console.State`, `ConsoleKey` `console.Key`, and `ControlKeyState`
  `console.ControlKeyState`. Signatures are the same, and fields but for a new one, `console.State.composing_digits`;
  what they read otherwise than before is under Fixed. The private `KeyParser.console` is a `console.State`.
- **The kitty graphics names are in `morse.graphics`**, without what the namespace says. Signatures, error sets and the
  bytes are the same, and fields but for the two gaps below. `Reply.graphics` holds a `graphics.Response`.
  - `parseGraphicsResponse` is `graphics.parse`, `transmitImage` `graphics.transmit`, `placeImage` `graphics.place`,
    `deleteImage` `graphics.delete`, `queryGraphics` `graphics.query`, `animateImage` `graphics.animate`,
    `composeFrames` `graphics.compose`, and `transmitFrame` `graphics.transmitFrame`.
  - `GraphicsResponse` is `graphics.Response`, `GraphicsFormat` `graphics.Format`, `GraphicsMedium` `graphics.Medium`,
    `GraphicsQuiet` `graphics.Quiet`, `GraphicsBytes` `graphics.Bytes`, `GraphicsImage` `graphics.Image`,
    `GraphicsRect` `graphics.Rect`, `GraphicsAction` `graphics.Action`, `GraphicsColor` `graphics.Color`, and
    `GraphicsCompose` `graphics.Blend` (`graphics.Compose` is the command).
  - The fields that hold them name them so, and take the same values: `Transmit.action`, `Transmit.format`,
    `Transmit.medium`, `Transmit.image`, `Transmit.quiet`, `Place.image`, `Place.quiet`, `Placement.source`,
    `DeleteTarget.frames`, `Delete.quiet`, `Frame.background`, `Frame.compose`, `Frame.format`, `Frame.medium`,
    `Frame.quiet`, `Animate.quiet`, `Compose.compose` and `Compose.quiet`.
  - `graphics_chunk_bytes` is `graphics.chunk_bytes`, `graphics_chunk_base64_max` `graphics.chunk_base64_max`,
    `graphics_placeholder` `graphics.placeholder`, and `graphics_placeholder_max` `graphics.placeholder_max`.
  - The same name inside: `ImageId`, `QueryImageId`, `ImageNumber`, `PlacementId`, `Pixels`, `Cells`, `CellOffset`,
    `PlaceholderPlacement`, `AnimationImage`, `Placement`, `Transmit`, `Place`, `DeleteTarget`, `Delete`,
    `AnimationState`, `Frame`, `Animate`, `Compose`, `Placeholder`, `placeholderRow`, `placeholderCell` and
    `PlaceholderError`.
- **`cursorTo` takes a `Position`**: `cursorTo(w, .{ .row = r, .col = c })`, and `cost.cursorTo` the same. A row and a
  column cannot be swapped without saying so.
- **`Position` replaces `CursorPosition` and `CursorCell`**, one struct with the same two fields. `parseCursorPosition`
  returns it, `Reply.cursor_position` holds it, and `CursorSpan.cells` and `ExtraCursorAt.Where.cell` name cells by it.
- **`KeyParser.min_buffer` is 107**, where it was 64: `KeyParser.init` asserts a buffer at least that long. A buffer
  declared as `[KeyParser.min_buffer]u8` needs no change; one with a length of its own from 64 to 106 bytes does. It is
  the longest sequence of a kitty key whose text a `KeyEvent` holds whole, with its alternates, modifiers, event type
  and serial. Such a key with more than four codepoints of text could be an `Event.overflow` in a buffer of the
  smallest size.
- **`Frame.gap` and `Animate.gap`, of `morse.graphics`, are a `graphics.Gap`**, a duration in milliseconds, where they were
  an `i32`: `.gap = .fromRaw(48)`. Zero and a negative gap mean what they did.
- **`Stripper.State.csi_parameter` and `Stripper.State.csi_intermediate` are `Stripper.State.csi`**: what may stand in
  a control sequence is the same in both. A `switch` over a `Stripper.State` that names every tag names this one.
- **`KeyParser.Skipping.sequence` is `KeyParser.Skipping.csi`, `KeyParser.Skipping.ss3` and
  `KeyParser.Skipping.escape`**, which end at different bytes: a `switch` over a `KeyParser.Skipping` that names every
  tag names these.

### Changed

- Pins aegis 0.6.0.

### Fixed

- A short escape or an `SS3` too long for `KeyParser`'s buffer ends its `Event.overflow` where a shorter one ends its
  `Event.unhandled`: at `0` to `?` for the one, and in front of a byte below `0` for the other.
- A control sequence with a parameter byte behind an intermediate, such as `CSI SP 1 m`, is ignored through its final
  byte, as a terminal ignores it, where the rest of it was text: `strip` and `Stripper` take all of it out, `parseCsi`
  frames all of it with `Csi.final` zero, and `KeyParser` hands it back as one `Event.unhandled`. Only `$` behind the
  number of a key still ends a sequence for `KeyParser`, as rxvt sends it: `CSI 2 $` is shift and insert.
- The documentation comments of `ByteCount` and `Csi` sit on the names they describe.
- The documentation of `cursorSave`, `scrollRegion` and `itermImageMultipart` says what a terminal does: mode 1049
  saves the cursor over the one `cursorSave` saved, setting a region moves the cursor to the top-left of the screen, and
  the sequence that names the file is as long as its name.
- `KeyParser.flush` and `undecided` read a held `ESC` and any byte that introduces a sequence as alt and that key, as
  they read `ESC [` and `ESC O`, so Alt+], Alt+Shift+P, Alt+Space and Alt with `!` to `/` arrive. The same two bytes
  followed by one that abandons the sequence are that key too.
- A sequence `KeyParser` reads that another one or a control cuts comes back as `Event.unhandled` up to that byte,
  where all of it after the `ESC` arrived as typed text; one too long for the buffer ends its `Event.overflow` there
  too, and the sequence that cut it is read.
- `Event.text` and `KeyEvent.text` hold no C1 control, as they hold no C0 control or DEL: `KeyParser` ends a run of
  text at one, which arrives as a key with no text, and leaves a control out of a kitty key's associated text;
  `KeyEvent.typed` gives a cluster with one no text.
- `KeyParser` reads a control behind a bare `CSI M` as itself, where it took the bytes as a mouse report: a mouse button
  is never one. Between `Event.paste_start` and `Event.paste_end` no `CSI M` is a mouse report, so one pasted in front
  of the end of the paste, alone or with a byte or two behind it, no longer hides that the paste ended.
- `parseCsi` frames a control sequence with a private marker anywhere but straight after the `CSI`, such as `CSI 1;?m`,
  with `Csi.final` zero: a terminal ignores all of it, where its other parameters were there to apply.
- A UTF-8 lead byte `KeyParser` cannot finish with the bytes behind it is dropped at once: those bytes, a lone `ESC`
  among them, no longer wait for as many more as the codepoint would take. `strip` and `Stripper` take out a lone C1
  byte behind such a lead byte at the end of the output too.
- `KeyParser` goes on from where it had got to in a sequence that arrives in many reads, rather than reading it from
  its start at each: a reply of a megabyte costs what its bytes do however it is cut.
- A kitty key whose associated text is more than four codepoints is read as that key, with its text up to
  `KeyEvent.text_capacity`, where the whole sequence was `Event.unhandled`.
- `CSI > 100 SP q`, the answer that no extra cursors are set, arrives as `Reply.extra_cursors` with none in it, where
  it was a terminal supporting nothing but that question; `probeMatches` and `probeAnswered` no longer take it for
  the answer to the probe's.
- `graphics.parse` reads past a key it does not name whatever its value, a letter or a negative number included, where
  a response holding `z=-1` or `t=d` was no response.
- `parseTextSize` ignores a key it does not know whatever its number, where one past 255 lost the text.
- A pointer that moves with no button held is `press` true and `motion` true in the X10 and rxvt reports and the
  Windows console records too, as in the SGR report, where they called every such move a release.
- `encodeKey` writes shift and a letter as its capital under the kitty flags that keep the legacy form, with alt held
  or without, when the event carries neither text nor a shifted form: alt, shift and `a` is `ESC A`.
- `encodeKey` keeps the modifiers held with a keypad key outside application mode, writing the key it stands for:
  alt and keypad 7 is `ESC 7`, control and keypad enter is control and enter.
- `Color.fit` weighs green as the redmean formula does, twice what it did, so a colour that differs from an entry
  mostly in green is no longer taken as near it: `rgb(50, 90, 50)` is bright black among xterm's sixteen, not black.
- A key coming up in win32 input mode is one release whatever the repeat count of its record, where the rest of the count
  arrived as repeats of a key no longer held.
- The second press of a double click on a Windows console is of the button that clicked, where it was named after the
  leftmost button held.
- A keypad digit typed into an Alt composition is reported neither down nor up when `report_key_up` is set; its
  release was reported alone.
- A control code composed with Alt and the keypad on Windows is the key it names: Alt and 013 is `Key.enter`.
- A C0 control inside a control sequence or a short escape no longer cuts it: `strip` and `Stripper` keep the control
  and take the whole sequence out, and `parseCsi` frames it to its final byte.
- `CAN` and `SUB` cancel a control string, as a terminal reads them: `parseControlString` ends it in front of them,
  not terminated, `strip` and `Stripper` keep the text after them, `KeyParser` reads them and what follows as keys, and
  no reply parser reads a string that holds one.

## [0.9.1] - 2026-12-20

### Changed

- Development on preflight 0.23.1, the workflow generated for it; `site` in ci/preflight.json says what the package
  is in a release's `site.json`.
- Development on preflight 0.21.1, the workflow generated for it. The consumer check no longer lists its packages by hand (`.packages`, gone in preflight 0.21): its build reads what a fetch of the package brings from its manifest.
- Pins aegis 0.5.1.
- Development on shakedown 0.8.0, where it pinned a81b600 under `?ref=v0.7.0`, a tag shakedown never
  had: preflight 0.23.1's release run refuses a pin that names no tag of its repository.

## [0.9.0] - 2026-11-27

### Breaking

- The type each public field holds is public, where it was private and a caller could not name what the field holds (glint Z012): `KeyParser.skipping` holds `KeyParser.Skipping`, `Stripper.state` `Stripper.State`. Each field stays private as its doc says; no field or behaviour changed.

### Changed

- morse's own development holds it to the family's policy: `"policy": "family"` in ci/preflight.json, beside the hardened profile ci/workflow.json already declares; the hardened and hardened-tsan legs pass.
- The development build pins preflight ci-standard 9c18016 and shakedown b99b768, the family's target, where it pinned preflight f991816 and shakedown 327bc61; ci.yml regenerated (`bay dev generate`).
- Pins aegis f52eabe (the aegis line, with `Id.raws`), the one aegis the family moves to together; the development build pins preflight ci-standard f991816 and shakedown 327bc61, whose fuzz runner takes the options preflight passes it; ci.yml regenerated (`bay generate`).
- Pins aegis dc3ed602, still 0.2.4: additive commits after 3c0b13e (the role declarations a linter reads, `lint_rules`; `eql` and `compare` on the checked integers; Duration's ratio, mod, negate and abs), the aegis reactor, airlock and the packages built with them pin, so a plain build holds one aegis. Nothing this package calls changed.
- Pins aegis 0.3 (breaking-0.3 a34e694) and shakedown on it, the one aegis the family builds with; morse uses nothing aegis 0.3 renamed.
- Mixed operators are parenthesized where Zig master refuses them as ambiguous (`a << b | c`, `a / b % c`): the parentheses say what Zig 0.17 already did, and nothing changes at runtime.
- Pins aegis 0.5.0.

## [0.8.6] - 2026-10-27

### Changed

- Pins aegis 0.2.2, the 0.2 line: `SecretBytes` holds no allocator.
- Development: developed with preflight 0.18.3 and shakedown 0.5.0, under the whole aegis pack. The conformance step's clipboard copy is bounded by its buffer; a longer write was copied past it.
- Development: the suite runs under the release tier's hardened profile (`bay hardened`, `bay hardened-fuzz`, `bay hardened-tsan`).
- Development: the conformance step pins ghostty's main (f54340a), where its Zig 0.17 port landed (ghostty-org/ghostty#14519), instead of the port's branch. ghostty now writes backspace with control, alt and shift as morse does, so that difference is no longer named.

## [0.8.5] - 2026-10-14

### Added

- Fuzz properties for `parseCsi` and `Reply.parse`, the two parsers of what a terminal sends that had none: what they frame or borrow lies inside the bytes, and a framed sequence frames again the same.

### Changed

- The parsers' fuzz properties take their input from shakedown's `gen.mutated`, which is what `testing/fuzz.zig` held: a failure now shrinks toward the parser's first example, where it shrank toward empty input.

## [0.8.4] - 2026-10-14

### Changed

- Pins aegis 0.1.6.

## [0.8.3] - 2026-10-13

### Fixed

- The README no longer calls the Zig 0.17 port unreleased; it shipped in 0.8.0.

## [0.8.2] - 2026-10-12

### Changed

- The tests take shakedown as bay gives it, with no `.aegis = .consumer` or `useAegis` binding: bay gives a graph one aegis, so shakedown's is this package's.

## [0.8.1] - 2026-10-12

### Changed

- Pins aegis 0.1.1, preflight 0.3.4 and shakedown 0.2.6.

## [0.8.0] - 2026-10-12

### Breaking

- morse is developed with [bay](https://github.com/pedronaugusto/bay): preflight and shakedown are dev dependencies, and the tests, examples, conformance and benchmarks are the development build's (`bay test`, `bay conformance`, `bay bench`). What a project that depends on morse builds is unchanged: the `morse` module over aegis.
- Graphics image IDs, image numbers and placement IDs now use `ImageId`, `ImageNumber` and `PlacementId` throughout commands, deletion ranges, placeholders and replies; construct with `fromRaw` and extract with `raw` at serialization boundaries. `queryGraphics` and `Probe.graphics_id` take nonzero `QueryImageId`, whose constructor rejects zero.
- Graphics rectangles, frame composition and image dimensions use `Pixels`; placement dimensions use `Cells` and parent offsets use signed `CellOffset`, preserving their representations and wire spelling.
- `Transmit` and `Frame` file sizes/offsets take `GraphicsBytes`. `Csi.len`, `ControlString.len`, `Reply.copySize` and `Event.copySize` return `ByteCount`; use `raw()` for slice and allocation byte lengths. `Placeholder.placement` takes `PlaceholderPlacement`, constructed with `init`, which rejects values above 0xffffff.

- Benchmark output is shakedown JSONL with nanoseconds per workload unit instead of tab-separated values and timing ceilings. Derived ratios and byte figures stay outside timed rows; byte budgets remain tests.

- Requires Zig 0.17.0; Zig 0.16 no longer builds morse.
- `ConsoleDecoder.altgr_window_ms`, the integer 50, is now `ConsoleDecoder.altgr_window`, a `std.Io.Duration`: the span a caller's timer waits before `flush` is a duration. `altgr_window.toMilliseconds()` is the old number.
- `placeholderRow` and `placeholderCell` return `PlaceholderError`, which is `Writer.Error || error{PlaceholderOutOfRange}`, and refuse a row or column the diacritic table cannot spell before writing anything; past it they read out of bounds in ReleaseFast.

### Added

- Every public function that returned an unnamed error set returns a named one: `CheckTextError`, `PrintableError`, `StripError`, `DecodeClipboardError`, `Event.CopyError`, `Reply.CopyError` and `Capability.DecodeError`. The errors in them are unchanged.
- `zig build bench` measures morse workloads through `shakedown.bench` in ReleaseFast; `zig build bench-build` compiles them, and local `zig build test` smoke-runs each row.
- `Probe` asks the terminal's colour count, `Co`, through XTGETTCAP, and routes its answer or refusal as `color_count`.
- `querySixelGraphics` and `parseSixelGraphics` ask and read XTSMGRAPHICS, how many colour registers a sixel image may use and how big it may be, as `Reply.sixel_graphics`; `sixelCursorRight` is mode 8452; `Probe` asks all three, as `sixel_registers`, `sixel_geometry` and `sixel_cursor_right`.
- `sixel` writes an image as a sixel string, from palette indices or from RGBA drawn in the nearest colour of a palette of up to 256, with the DECSIXEL parameters the caller gives and a band at a time from a fixed block of stack; `itermImage` and `itermImageMultipart` send a file as an iTerm2 inline image in one `OSC 1337` or as `MultipartFile`, `FilePart`s and `FileEnd`; `cost` counts all three.
- `Color.fit` and `Style.fit` turn a colour into the nearest one a terminal of a given `Color.Profile` shows: direct colour onto the 256-colour cube and grey ramp, any colour onto the sixteen theme slots (the terminal's, as `Color.Slots`, or xterm's), or none at all with attributes kept. Nearest is the redmean distance with anstyle-lossy's tie-break, and agrees with an exhaustive search over every 24-bit colour.
- `strip` and `Stripper` remove control sequences, control strings, short escapes and C1 controls from terminal output, whole or a read at a time with no buffer for a sequence cut between reads; the C0 controls stay, and the conformance step checks the result against the text the emulator prints.
- `encodeKey` writes a `KeyEvent` as the bytes a terminal sends for it, in the kitty keyboard protocol for any set of flags and in the legacy encodings with `modifyOtherKeys`, DECCKM, DECKPAM and DECBKM, and `cost.encodeKey` counts them; with every kitty flag set `KeyParser` reads each key back as itself, and the conformance step compares the bytes with ghostty's encoder.
- `parseHyperlink` and `parseTextSize` read the bodies of OSC 8 and OSC 66 back into a `Hyperlink` and a `SizedText`, the inverses of `hyperlinkStart` and `textSize`; the test-only OSC 66 reader is gone.
- `paletteRgb` gives the colour of a 256-colour palette entry above the sixteen theme slots: the cube and the grey ramp terminals start with.
- `KeyEvent.typed` builds the keypress that types a cluster with given modifiers, carrying its text on the parser's terms.
- `toCellsAt` converts a mouse report into its cell and the position inside that cell for a fractional cell size, agreeing with `toCells` for whole-number sizes.
- `KeyParser.undecided` says whether what is pending is the lone `ESC`, `ESC [` or `ESC O` that only a timeout settles; `flush` settles exactly those.
- `applySgr` applies the parameters of a `CSI ... m` to a `Style`, reading back everything `diffStyle` writes, superscript and subscript included; `parseCsi` and `parseControlString` frame control sequences and control strings in a byte stream, and `KeyParser` frames its control strings with the latter.
- `cost` counts the bytes the style, cursor, erase, repeat, mode, hyperlink and text-size writers write for given arguments, running the same spelling code into a counter.
- `zig build test -Dtest-filter=...` runs the named part of the suite.
- `examples/quickstart.zig`, compiled and run by `zig build examples`, is the README's usage block.

### Changed

- The Smith fuzz tests are shakedown `check` properties.
- Benchmark timing, warmup, sampling, statistics, formatting and comparison come from published shakedown; build, smoke and A/B steps come from preflight. The original terminal workloads and parser grid remain.

- morse's manifest no longer names the terminal emulator its conformance build feeds: that build has a manifest of its own under `conformance/`. A program that depends on morse never fetches or compiles the emulator, with `--fetch=all` too, so a Zig the emulator's build script refuses can no longer fail that program's build once the emulator is in the package cache.
- A fetched morse holds only what building it needs: `build.zig`, `build.zig.zon`, `src`, `LICENSE`, `README.md` and `CHANGELOG.md`; the benchmarks, examples, conformance build and CI files stay in the repository.
- `KeyParser`'s own state is documented `Private:` field by field; `report_key_up` and `mouse_pixels` are the fields a caller sets.
- Safe builds assert buffer, UTF-8, base64 and SGR bounds.
- Encode base64 for OSC 52 and kitty graphics straight into the writer's buffer with the standard library's encoder, as many groups as fit at a time, rather than four characters per write; the chunks and bytes written are unchanged.
- Spell the named modes, `mouse` and `mouseOff` at compile time and write each as one copy; `setMode` with a runtime number formats it as before, and the bytes written are unchanged.
- Check text for controls a vector at a time, and have the title, icon name, working directory, hyperlink and notification writers copy their text into the writer's buffer in one pass that checks it; the bytes written are unchanged.
- Spell style changes once into a stack buffer with a decimal table, pricing the reset spelling by counting instead of formatting it; the bytes written are unchanged.
- Read single-byte ASCII and plain CSI values without copying them, and resume incomplete sequences after appending new input.
- The conformance build is assembled under the cache and run there, its manifest written from morse's own pins (preflight's `addNestedBuild`); its `build.zig.zon` is no longer kept in the tree.
- Pins aegis 0.1.0; developed with preflight 0.3.0 and shakedown 0.2.0.

### Fixed

- `CSI 1:$` is no longer read as rxvt's shifted Home: the number must be bare, as the framer already required.
- Associated text is read from the arrow, home and end finals (`CSI 1;6;97 H`) as it is from `CSI u` and `CSI n ~`, which is how the kitty encoder writes it.

- `strip` works in place as documented: `strip(buf, buf)` panicked with `@memcpy arguments alias` in safe builds, and was undefined behaviour in ReleaseFast, once a run of text overlapped where it was written.
- `KeyParser` frames `CSI Ps ; Pm $ y`, the ANSI-mode DECRPM reply, whole as `Event.unhandled`; `$` is rxvt's shifted-key final only after one number that names a key. It used to split into an unhandled `CSI Ps;Pm $` and a typed `y`.
- `KeyParser` reads `ESC [` or `ESC O` followed by a control byte as alt+`[` or alt+`O` and then the control, as `flush` reads the same two bytes; the alt was dropped before.
- The relative moves (`cursorUp`, `cursorDown`, `cursorRight`, `cursorLeft`, `cursorNextLine`, `cursorPrevLine`), the scrolls (`scrollUp`, `scrollDown`), the edits (`insertLines`, `deleteLines`, `insertChars`, `deleteChars`, `eraseChars`) and `repeatChar` write nothing for a count of 0, and `cost` gives 0 for them; they wrote `CSI 0 final`, which a terminal reads as a count of 1. Positions (`cursorTo`, `cursorColumn`, `cursorRow`) are still written as given, and 0 reads as 1.
- `KeyParser` reads F21 to F25 in the `CSI 42 ~` to `CSI 46 ~` form ghostty writes them in; they came back as unhandled sequences before.
- Astral characters composed with AltGr keep their text and ordinary modifiers in console records and win32 input mode.
- Overflow recovery retains an undecided ESC at the buffer boundary and counts it when flushed.
- The console docs say which records settle a held Ctrl press and which keyboard protocols report releases.
- The writer and layout docs describe calls that emit several sequences and the records with an extern layout.
- The state-ownership docs distinguish the byte-stream parser from the Windows console-record decoder.
- The key module docs direct mouse reports and query answers to Event.mouse and Event.reply.

## [0.7.0] - 2026-09-30

### Changed

- OSC text writers refuse C0 controls and DEL before writing anything;
  `checkText` and `printable` let a caller check text first or strip them
  on purpose.

### Added

- `KeyEvent.matches` compares a shortcut across encodings, typed text and
  shifted codepoints, ignoring lock states.
- `Event.copy` and `Reply.copy` keep borrowed fields in caller-owned
  storage, sized by `copySize`.

## [0.6.0] - 2026-09-29

### Breaking

- **`KeyParser` reads what it frames.** A mouse report is `Event.mouse`, and
  an answer to anything this package asks -- DECRPM, DA1, DA2, XTVERSION,
  the kitty keyboard flags, `modifyOtherKeys`, OSC 4, 10, 11 and 12, the
  window and cell sizes, a graphics response, the cursor position,
  XTGETTCAP, OSC 52 and the extra-cursor replies -- is `Event.reply`, a new
  `Reply` union holding the answer as the parser that reads it returns it.
  `Event.unhandled` is left for a sequence that answers nothing asked. A
  program that matched `.unhandled` and called a parser matches the arm
  instead. `KeyParser.mouse_pixels` marks SGR reports as pixels for a
  program that asked for mode 1016, since the report cannot say so.
  `Reply.parse` reads a sequence a program framed itself, and
  `probeAnswered` says which question of a `Probe` an event answers.
- **`Probe` asks whether the terminal takes 24-bit colour.** A new
  `truecolor` question, on by default, asks XTGETTCAP for `Tc` and `RGB`
  among the identifying questions; a reply naming either, known or not,
  answers it.
- **`Probe` asks whether a mouse report can count pixels.** A new
  `mouse_pixels` question, on by default, asks DECRQM for mode 1016 beside
  the other mode questions, so a program learns it can ask for
  `Mouse.Encoding.sgr_pixels` before it does. The whole probe is nineteen
  questions in 160 bytes.

- **`Probe.graphics_id` has no default.** The graphics question's answer is
  told from an answer about a picture by this id alone, and the default of 31
  sat inside the range a program is as likely as not to use for its own
  pictures. The program now picks one it never sends a picture under.
- **`Mouse` is one motion and one encoding.** It was seven independent flags,
  one per DEC private mode, and a terminal does not keep the mouse that way:
  it holds one motion setting (1000, 1002, 1003) and one encoding setting
  (1006, 1015, 1016), and a mode written off resets its whole setting. So
  `mouse` could turn the mouse off while turning it on -- press, drag and SGR
  wrote `1002h` then `1003l`, which leaves no reports at all, and `1006h`
  then `1015l` left the X10 encoding. `Mouse` is now
  `{ motion: Motion, encoding: Encoding = .sgr }`, with `Motion` one of
  `press`, `drag`, `any` and `Encoding` one of `sgr`, `sgr_pixels`, `rxvt`,
  each carrying its mode `number()`. `mouse` writes every other mode of both
  settings off -- X10 (9) and UTF-8 (1005) included -- then one `h` for the
  motion and one for the encoding, which is exact on the terminals that keep
  one setting each and on those that keep a flag per mode. `mouseOff` turns
  all eight off. `.{ .press = true, .sgr = true }` becomes
  `.{ .motion = .press }`, and `.drag = true` becomes `.motion = .drag`.
- **Focus reports left `Mouse`.** `Mouse.focus` switched mode 1004, the same
  mode as `focusEvents`, so a mouse call could turn focus reports off by
  leaving it out. `focusEvents` is now the one way, and no mouse call touches
  mode 1004.
- **`ConsoleDecoder.next` is `ConsoleDecoder.feed`, and gives back a
  `ConsoleEvents`.** A left-Ctrl press held in case right Alt followed it for
  AltGr was dropped when the next record was a key: `next` returned that key
  and nothing else, so control and C came out without the Ctrl press before
  it, and a Ctrl tap with releases reported came out as a release alone. One
  record can stand for two events, and `feed` returns both, the Ctrl press
  first: `var events = decoder.feed(record); while (events.next()) |event|
  ...`. `ConsoleEvents` is new. A mouse or size record settles the held Ctrl
  press the same way; before, it came out after them, or at the next `flush`.

### Changed

- `parseGraphicsResponse`'s documentation no longer says this package writes
  no graphics commands, which stopped being true when it began to.
- The conformance step checks the emulator's whole mouse after `mouse` and
  `mouseOff` from every state other programs can leave the eight modes in,
  and across every change from one mouse to another: the motion and encoding
  in effect, and which modes it would report set.

### Fixed

- The unsided `VK_CONTROL` and `VK_MENU` are the right-hand key when the
  record's enhanced bit says so: right Ctrl and right Alt, from a console
  record and from a win32 input mode sequence alike. They were always the
  left key.
- `ConsoleDecoder` hid every Ctrl and Alt key while AltGr was held, where it
  means to hide AltGr's own two: the unsided codes are now read by side, so a
  right Ctrl or a left Alt pressed with AltGr down is reported. AltGr also
  ends on any key record that says neither of its keys is down, so releases
  lost to another window no longer leave the next right Alt hidden.

## [0.5.0] - 2026-09-20

A pass over every finding of a second read, two of them shapes in the graphics
writer that could only be fixed by changing a type, and the two key
vocabularies the input side still lacked.

### Breaking

- **`Placeholder.placement` is a `u24`.** A placement id is carried in the
  underline colour, which has twenty-four bits; a thirty-two-bit field emitted
  its low bits and two placements could alias. The field is now the width
  the protocol carries.
- **An animation command names its image.** The animation frame and control
  commands took an optional image and emitted nothing to name it when it was
  left out, which a terminal ignores. The image is a required field.

### Added

- Linux virtual-console F1–F5 sequences decode as function-key presses.
- rxvt modifier finals decode shifted and controlled cursor, editing, and
  function keys.
- `Events` exposes the input it did not consume, so a feed stopped early can
  be resumed from its tail without losing bytes.

### Changed

- The capability probe keeps its timeout armed after the DA1 reply and routes
  the replies that arrive after it: a multiplexer can answer DA1 locally
  before an earlier forwarded query returns from the terminal behind it.

### Fixed

- A control string whose body already ended in BEL and carried a later ST was
  accepted as one sequence; the shared terminator rule now refuses it.
- An Alt composition of an astral character on the Windows console arrived as
  a release across its two UTF-16 halves and was dropped; it is a press.
- Windows console AltGr record pairs produce only their composed character.
- Windows console mouse events name the button that changed while another
  button remains held.
- The conformance step requires its full count of assertions, so a check
  removed by mistake fails the build rather than passing quietly.
- Startup probes keep collecting after DA1 so multiplexed replies that take a longer path are not lost.
- Windows console input reports astral characters composed with Alt as presses.
- Breaking: `Placeholder.placement` is `u24`, preventing placement IDs from losing their high byte on the wire.
- `Events.remainder` lets an input iterator hand its unread tail back to the next feed without losing bytes.
- Breaking: `Frame.image`, `Animate.image` and `Compose.image` are required `AnimationImage` values and cannot emit an animation command without `i` or `I`.
- Control-string parsers reject input containing an earlier terminator instead of merging separate sequences.

## [0.4.0] - 2026-09-19

Four protocols on the writing side, a layout a renderer can put in a cell, one
write that asks a terminal everything at once, and the numbers to show what
all of it costs. On the input side a run of text is one event rather than one
event per character, and a reply too long for the buffer is reported rather
than let through as keys nobody typed. A new build step feeds every writer to
a terminal emulator and checks what it did.

### Breaking

Every one of these is a name or a shape that changed. Nothing depends on this
package yet, so they are fixed now rather than carried.

- **`Color` is an `extern struct`, not a tagged union.** It is a `kind` tag
  and three channel bytes — four bytes, exactly what the union was — because
  `Style` holds three of them and a renderer holds a `Style` in every cell,
  and Zig will not put an auto-layout union inside an `extern struct`. A
  union there would stop a cell being `extern`, which would stop a row of
  cells being compared with `memcmp`, which is the comparison a renderer
  makes most.

  Writing one is shorter than it was, not longer:

  | before | now |
  | --- | --- |
  | `.default` | `.default` |
  | `.{ .ansi = .red }` | `.ansi(.red)` |
  | `.{ .palette = 196 }` | `.palette(196)` |
  | `.{ .rgb = .{ .r = 255, .g = 128, .b = 0 } }` | `.rgb(255, 128, 0)` |

  Reading one changed: `switch (color)` becomes `switch (color.kind)`, and
  the payload comes out through `index()`, `toAnsi()` or `toRgb()`.
  `Color.fromRgb` builds one from what `Rgb16.to8` gives back, and
  `Color.eql` compares two the way the protocol does — the channels of
  anything but an `.rgb` colour are not part of its meaning, so a hand-built
  `.{ .kind = .default, .r = 9 }` is still the default colour and `diffStyle`
  writes nothing for it.

- **`Style` is an `extern struct`**, 22 bytes, aligned to one, with no
  padding. A cell holding one is `extern`; a row of those compares in one
  call, and the `comptime` block under Added is what keeps those three
  numbers true.

- **`CursorColor` has the same shape**, for the same reason and with the same
  spelling: `.unset`, `.special`, `.rgb(255, 0, 0)`, `.indexed(9)`, read by
  switching on `space`. Its tag values are the protocol's own `COLOR_SPACE`
  numbers, which is why they run 0, 1, 2, 5.

- **Every other record in the package is `extern`** so it can be stored
  wherever a cell or a log entry can: `Rgb`, `Rgb16`, `MouseEvent`, `Resize`,
  `CursorPosition`, `ExtendedCursorPosition`, `CursorCell`, `CursorRect`,
  `Placement` and `GraphicsRect`. No field name or type changed; only the
  layout is now the declared one.

- **`Event` gained a variant**, `color_scheme`. A switch over it that listed
  every case has to be told.

- **`Style` gained a field**, `script`, SGR 73/74/75.

- **`GraphicsResponse` and `parseGraphicsResponse` moved** from `device.zig`
  to `graphics.zig`, beside the commands that provoke them. The names
  `morse.GraphicsResponse` and `morse.parseGraphicsResponse` are unchanged;
  only the file is.

- **`win32.keyFromFields` is no longer public.** Nothing outside its own file
  ever called it.

- **`fromInputRecord` is gone; `ConsoleDecoder` replaces it.** Pairing the
  halves of a character needs memory, and a function has none. A caller
  keeps one decoder and calls `next` with each record:
  `var records: morse.ConsoleDecoder = .{ .report_key_up = false };` then
  `records.next(record)`. It returns the same three events on the same
  terms, plus null while a character is still half-arrived.

- **`Event` gained two variants**, `text` and `overflow`. A switch over it
  that listed every case has to be told.

- **A run of printable text no longer arrives as one `KeyEvent` per
  character.** Two or more printable codepoints in a row are one
  `Event.text` holding the run; one on its own is still `Event.key`.

### Added

- **The kitty graphics protocol, written as well as read.** `transmitImage`
  sends an image — direct, from a file, from a temporary file or from a
  shared memory object, as RGB, RGBA or PNG, deflated or not — and chunks it
  by the protocol's own rule: 3072 bytes of payload per sequence, which is
  exactly 4096 base64 characters, `m=1` on every sequence but the last, and
  no `m` key at all when the whole payload fitted in one. `placeImage` shows
  a transmitted image, with every display key the protocol has — the source
  rectangle, the offsets inside the first cell, the columns and rows, the
  z-index, whether the cursor moves, a virtual placement, and a parent to
  place against. `deleteImage` takes images or placements away, with all
  eleven targets in both spellings: the lowercase that keeps the pixels so
  the picture can come back without being sent again, and the uppercase that
  frees them. `queryGraphics` sends the one-pixel query that says whether the
  terminal implements any of this. `Quiet` is the `q` key — answers, failures
  only, or silence.

  The Unicode placeholder path is here too: `placeholderRow` writes a row of
  U+10EEEE cells with the image id in the foreground colour, the placement id
  in the underline colour, and the row, column and top byte of the id in the
  protocol's combining diacritics; `placeholderCell` writes one cell.
  Together with a virtual placement they put an image on screen through a
  program that knows nothing about graphics but passes text through.

  Animation is a writer family of its own, because `a=f`, `a=a` and `a=c`
  give `c`, `r`, `z`, `X` and `Y` meanings of their own, so one encoder for
  all of them would be shadowed rather than shared. `transmitFrame` sends a
  frame — which frame to edit, which frame's pixels to build it on, the
  composition mode, the gap in milliseconds, the background colour, and where
  in the frame the rectangle lands — through the same chunker as an image,
  with the `a=f` the protocol asks for on every chunk of a frame.
  `animateImage` names the current frame, sets a frame's gap and the loop
  count, and stops, runs or loads. `composeFrames` copies a rectangle from
  one frame onto another, which changes a frame without sending pixels
  again. `Frame`, `Animate` and `Compose` are the three commands,
  `AnimationState` the `s` key, `GraphicsCompose` the blend-or-overwrite
  choice, and `GraphicsColor` the 32-bit RGBA canvas colour.

  What is still not here is the lifecycle above the bytes: which ids are
  free, what has been acknowledged, and what is on screen need state between
  frames, and nothing here keeps any.

- **The colour scheme.** `colorScheme`, mode 2031, asks the terminal to say
  so whenever its palette turns light or dark; `queryColorScheme` writes
  `CSI ? 996 n` to ask once. Either way the answer is `CSI ? 997 ; 1 n` or
  `CSI ? 997 ; 2 n`, which `KeyParser` decodes into a new `Event.color_scheme`
  and `parseColorSchemeReply` reads on its own. It is the one private report
  a terminal sends unasked, which is why it is an event rather than a reply
  to fetch. A program that picked its colours from the background it found on
  startup has had no way until now to hear that the background changed.

- **Text sizing, OSC 66.** `textSize` draws a piece of text at a scale, in a
  stated number of cells, optionally at a fraction of the cell size and
  aligned within it — headings, superscripts, subscripts. The `w` key is the
  half that matters even to a program scaling nothing: it tells the terminal
  how many cells the text occupies, which is the disagreement between program
  and terminal that breaks a drawn interface. Nothing answers this sequence
  and no query asks whether it is implemented; a terminal without it draws
  the text at one size, which still reads correctly.

- **The multiple cursors protocol.** `extraCursors` asks the terminal to draw
  real cursors at cells or over rectangles, so an editor showing the same
  edit in eight places stops faking seven of them out of reverse-video cells
  that do not blink with the real one. `extraCursorsClear` takes them all
  away, `extraCursorColor` sets the pair of colours they share.
  `queryExtraCursorSupport`, `queryExtraCursors` and
  `queryExtraCursorColors` ask what the terminal can do, what is set, and
  what colour it is drawing them in; `parseExtraCursorSupport`,
  `parseExtraCursors` and `parseExtraCursorColors` read the three answers.
  The set-cursors reply carries an unbounded list, so it comes back as an
  iterator over the bytes rather than an array — `ExtraCursors` yields one
  `ExtraCursorAt` per place, flattening the blocks, and drops co-ordinates
  that do not make up a whole cell or rectangle, as the protocol requires of
  a terminal reading the same list.

- **`repeatChar`**, REP. A run of one glyph is the only thing a terminal can
  be told to draw in fewer bytes than the glyphs take: eighty spaces become a
  space and five more bytes. It must follow the glyph immediately, and a
  terminal that does not implement it draws a shorter run rather than a wrong
  one.

- **`iconName`**, OSC 1, the short label shown where a title will not fit.

- **`Style.script`**, SGR 73, 74 and 75: superscript and subscript, diffed
  like every other attribute. One field rather than two flags, because 74
  replaces 73 rather than joining it.

- **`src/bench.zig`**, which measures what the hot paths cost and asserts a
  budget beside each number, so a change that makes one of them
  algorithmically worse fails the build. The byte budgets are exact and the
  same everywhere; the time ceilings are wide, because the suite runs in four
  optimize modes on three operating systems. A megabyte of pixels costs 3,094
  bytes of framing, 0.22% of the payload, and the number is checked against
  the formula rather than against a recorded figure.

- **A `comptime` block pins `Style`'s layout** — no padding, an alignment of
  one, and `Color` four bytes aligned to one — so a field of a wider type
  added anywhere but the front fails the build instead of opening a hole for
  a byte comparison to read.

- **The Windows console keyboard reaches what it could not.** A character
  outside the basic plane arrives as two records carrying the halves of a
  UTF-16 surrogate pair, and both halves used to come back as nothing; they
  are now paired, in both shapes — `ConsoleState` is the one `?u16` it takes,
  and `KeyParser` keeps one for mode 9001. A character composed by holding
  Alt and typing digits on the keypad rides the Alt key **coming up**, which
  the key-up filter dropped and mode 9001 skipped; the digits are now held
  and the character is reported as a press, which is what it is. And AltGr
  sets the right-Alt bit and a control bit together, which is
  indistinguishable from control and alt except that it also produced a
  character — so a record with right Alt, a control bit and a character of
  its own is reported as the character, with neither modifier.

- **A second framer, and a differential test against it.** The parser is
  recursive descent; the framer beside it in the suite is the same grammar
  as a state machine, written from the specifications rather than from the
  code, and the two must frame any stream into the same sequences — the
  same starts, the same lengths, the same order. A fixed-seed sweep of
  20,000 generated streams runs on every build, and a fuzz target searches
  past it; the generator builds streams out of real sequence shapes, whole
  and truncated, and raw bytes, because two framers differ on the shapes
  somebody designed rather than on noise. 200,000 streams and 2.7 million
  framed sequences agree.

- **`Probe`: the startup questions in one write and one waiting window.** Every
  question here already had a writer and every answer a parser; what was
  missing was a useful order inside one timeout. `Probe.write` asks seventeen questions
  in 129 bytes — the cursor position first, because a terminal that does not
  consume a sequence it did not recognise bleeds the rest of it onto its own
  output and a report that comes back first drags that out in front; the OSC
  colour queries next, because a multiplexer forwards those and the answer
  takes the long way round; DA2 late, because it identifies nothing alone;
  DA1 last, because nearly every terminal answers it. DA1 proves the input
  path works but does not end the probe: a multiplexer may answer it locally
  before an earlier forwarded reply returns. `probeMatches(reply,
  question)` routes the answers — a reply answers at most one of them, which
  the suite checks over every question and every real reply. Each field
  turns one question off; DA1 is written whatever they say.

- **`kittyKeyboardSet`**, `CSI = flags ; mode u`: the flags in effect
  changed without the stack. It is the only way to change them that does not
  push, and the stack is per screen, finite — a push onto a full one throws
  the oldest entry away — and unwound only by `kittyKeyboardPop`, which
  clears every flag when it is popped past empty. Push once on entry, pop
  once on exit, and use this in between. `KittyFlagChange` is the three
  modes: `.replace`, `.add`, `.remove`. The doc comments on push and pop now
  say the three things about the stack that decide how to use it.

- **The XTMODKEYS writers and their reply.** `modifyKeys` sets one of the
  seven key-modifying resources, `modifyKeysReset` puts them all back as the
  terminal had them, `queryModifyKeys` asks what one is set to, and
  `parseModifyKeysReply` reads the answer. `KeyParser` has decoded
  `modifyOtherKeys` — `CSI 27 ; modifiers ; codepoint ~` — since 0.2.0 and
  nothing here could ask a terminal for it; the resource is zero by default,
  so asking is the whole of how those reports are turned on. A null value
  writes the resource back to what the terminal started with, which is not
  the same as writing zero.

- **A run of printable text is one event.** `Event.text` hands the run back
  as a slice of the parser's buffer, the way `Event.unhandled` hands back a
  sequence, so a paste costs one event and no copying rather than a
  forty-four-byte `KeyEvent` built per character. A single printable
  codepoint is still a keypress and still arrives as `Event.key`, because
  that is what it is. A megabyte of pasted text through a 16 KB buffer read
  in one go measures 1,830 MB/s against 118.6 for a `KeyEvent` per
  codepoint, and 0.4 before the top-up change below.

- **A sequence longer than the buffer is reported rather than let through.**
  `Event.overflow` carries how many bytes went, and the parser skips to the
  end of that sequence before reading anything else — so what comes next is
  the next sequence, not the middle of the one that did not fit. Before
  this, a 412-byte OSC 52 reply against a 64-byte buffer became 347
  keypresses: the parser cleared its buffer and started reading base64 as
  input. `KeyParser.flush` reports an over-long sequence whose end never
  arrived, and `KeyParser.min_buffer` now says plainly that it covers keys
  and that the replies a program asks for are its own to size for.

- **`zig build conformance`: the writers, fed to a terminal.** Byte-exact
  tests say morse writes what the specifications say; they cannot say a
  terminal accepts them. The new step builds a terminal emulator from source,
  feeds it every writer, and asserts on the state the emulator ends up in —
  the cursor, the modes as DECRQM reports them, the style after all 676
  diffs, the screen after each erase and scroll, the title, the cell under a
  hyperlink, the keyboard flags, the image and its placement. Then the other
  direction: the emulator's own replies come back through the parsers here,
  and the probe's seventeen questions go out in one call and are routed by
  `probeMatches`. 1,050 assertions, and two named skips — this emulator has
  neither superscript nor a multiple cursors protocol. The emulator is a lazy
  dependency pinned to a commit and asked for only when morse is the root
  package, so a program that depends on morse fetches nothing. CI runs the
  step on Linux and macOS.

### Changed

- **Every number is written by hand rather than through the formatter.**
  `seq.writeInt`, `writeSigned` and `writeHex` fill a stack buffer from the
  back and write the run once. Measured on the machine this was written on,
  the hand encoder is 2.24x in Debug and 1.31x in ReleaseSmall, and **0.92x
  in ReleaseSafe and 0.94x in ReleaseFast — slower**, because the optimiser
  inlines the formatter's own fast path there. Debug and ReleaseSmall are
  where the suite and most development run, and a writer with no comptime
  format machinery in it is a smaller one; that is the whole of the case.
  The suite asserts it stays within half again of the formatter in any
  optimize mode, and that it agrees with the formatter on every value to ten
  thousand and at both ends of the range.

- **The base64 codec moved to `src/base64.zig`**, which the clipboard and the
  graphics transmit now share. It was spelled once and used once before; two
  users is one too many for a copy. No public name changed.

- **`syncOutput` says what it is.** Mode 2026 is a bracket around one frame,
  not a mode to set on entry; it does not nest; and each half goes out as its
  own eight-byte sequence, because at least one terminal matches those eight
  bytes rather than parsing the parameter list. The README block and the
  example now show it around the frame rather than beside `altScreen`, and
  the suite pins both halves and asserts that no writer here ever puts two
  modes in one sequence.

- Every module's doc comment now says what the file will never hold, beside
  what it does.

- **`diffStyle` writes the shorter of the difference and a reset.** The
  difference is short when little changed and long when much did: coming
  back from an everything-on style costs
  `CSI 22;23;24;25;27;28;29;55;75;39;49;59m`, thirty-eight bytes, where
  `CSI 0 m` costs four and leaves the terminal in exactly the same style. A
  leading `0` costs two bytes and buys every off code at once, so the two
  spellings are priced with `Writer.Discarding` — the same code that writes
  the bytes, so there is no second encoder to keep in step — and the shorter
  one goes out. Over a nine-style matrix, all eighty-one pairs, 1,703 bytes
  become 1,312, a fifth off, with the reset shorter on 51 pairs and by up to
  34 bytes; over a 200x60 frame of eight runs a row it is 10,978 against
  8,515. Pricing costs a pass: a call that turns nothing off skips it, since
  a reset would then have to restate everything the difference left alone,
  and the rest measure 35 ns against 14 in ReleaseFast. `src/bench.zig`
  budgets the matrix and the frame rather than the old worst case.

- **`Color.eql` is the byte comparison.** Every constructor already zeroes
  the channels its kind does not use, so a colour has one spelling and the
  two relations cannot disagree — which is what the `extern` layout is for:
  a renderer comparing rows of cells with `memcmp` and a renderer comparing
  styles field by field must find the same cells changed. Before this, `eql`
  ignored the unused channels and a test asserted that the two answers
  differed; that test is replaced by one asserting they agree, over every
  colour the constructors can make. A colour written out field by field with
  a stray byte in a channel its kind does not use is now unequal to the
  colour it means, and the doc says so.

- **Every reply parser reads an omitted parameter as its default.** ECMA-48
  says a parameter left out takes its default value, and terminals use that:
  a real DA1 reply is `CSI ? 62 ; 52 ; c`, three parameters with the last
  omitted, and refusing it refused the common reply every startup
  probe. `parseDeviceAttributes`, `parseSecondaryDeviceAttributes`,
  `parseModeReply`, `parseKittyKeyboardReply`, `parseWindowSize`,
  `parseColorSchemeReply` and `parseExtraCursorSupport` default to zero;
  `parseCursorPosition` and `parseExtendedCursorPosition` default to one,
  which is what a cursor report counts from. The separators stay
  compulsory — an empty parameter is a parameter, and a missing `;` is a
  reply of a different shape — and digits that do not fit in the field are
  still a reject rather than a default. The suite carries the DA1, DA2 and
  XTVERSION replies real terminals send, collected off the wire.

- **`KeyParser` tops up its buffer when the buffer empties, not once per
  event.** A top-up moves whatever is unread to the front of the buffer, so
  one per event cost the whole buffer per keypress — and the bigger the
  buffer a caller sized, the slower the parser ran, which is backwards and
  is exactly where the README's advice to size for an OSC 52 reply leads. A
  megabyte of text through a 16 KB buffer read in one go measured 0.4 MB/s
  before and 118.6 MB/s after; the grid of buffer and read sizes reads flat
  now, where it ran from 0.4 MB/s to 140. `src/bench.zig` measures that
  whole grid rather than the one corner of it where the cost could not
  show.

### Fixed

- **`zig build test --fuzz` compiles and runs.** The fuzz targets have
  carried seed corpora and real invariants since 0.2.0 and had never run as
  fuzzers: under `-ffuzz` the shipped test runner hands `@errorReturnTrace()`
  to a function taking the other `StackTrace`, which is a type error at every
  fuzz call site. The test module turns error tracing off, which costs
  nothing a fuzz run wants — the input is the report — and the thirty-one
  targets now search, one corpus each.

- **Three doc comments said things the field does not do.** `unicodeCore`
  said a terminal answering `not_recognized` to mode 2027 measures by
  codepoint; at least one answers that deliberately and clusters by grapheme
  regardless, so the answer is not a capability test and there is none.
  `inBandResize` did not say that the report arrives on being enabled, nor
  that `permanently_reset` is a no as much as `not_recognized` is.
  `queryMode` now gives the only rule that survives contact with real
  terminals: three of the five states mean the mode is there, the other two
  and silence mean it is not, and anything finer is a coin toss.

- **A sequence lying across the end of the buffer is no longer dropped.**
  The drop that exists for a sequence longer than the buffer fired whenever
  the buffer was merely full and the sequence at its head unfinished, which
  the per-event top-up arranged constantly. Ordinary input lost about a
  quarter of its events, and lost them silently.

## [0.3.0] - 2026-09-14

### Added

- **The extended cursor position report, DECXCPR.**
  `requestExtendedCursorPosition` writes `CSI ? 6 n`, and
  `parseExtendedCursorPosition` reads the `CSI ? row ; col ; page R` answer
  into an `ExtendedCursorPosition`. It is the plain CPR with a private
  marker, and the marker is carried through into the report, so a program
  that asked both questions can tell the two answers apart — which is why
  this is a second parser rather than a wider first one. A terminal emulator
  has one page and answers 1; the field is reported rather than dropped,
  because a parser that discarded it would not have read the whole report.
- **`Mouse.rxvt`**, mode 1015, beside the other six mouse modes `mouse`
  switches. `parseMouseRxvt` has read that encoding since 0.2.0, and nothing
  here could ask for it or, more to the point, say `l` for it: a terminal left
  in mode 1015 by something earlier kept sending rxvt reports through every
  `mouse` and `mouseOff` call a program made. Both now write one more
  sequence, `CSI ? 1015 h` or `CSI ? 1015 l`, in mode-number order with the
  rest.
- **The pointer's shape, OSC 22.** `pointerShape` tells the terminal what to
  draw under the mouse — the hand over a hyperlink, the resize arrows over a
  split bar — and `pointerShapeReset` puts it back. The terminal owns the
  pointer and knows nothing about what the program drew beneath it, so there
  is no other way to say. `PointerShape` names the shapes as CSS names them,
  which is the vocabulary kitty introduced for this sequence and the
  terminals after it took up; xterm's OSC 22 names the X cursor font instead,
  and nothing is acknowledged either way, so a program writes the right shape
  and accepts that some terminals leave the pointer alone.

### Changed

- `Mouse` gained a field, so it is one bit wider. It is a `packed struct`,
  and code that bit-casts one rather than naming its fields has to be told.

## [0.2.0] - 2026-09-14

Everything a program needs below a TUI framework, on both sides of the wire.

### Added

- **Keyboard input.** `KeyParser` turns a byte stream into `Event`s over a
  buffer the caller owns: the kitty keyboard protocol at every flag level
  (`CSI u` with alternate keys, event types and associated text), the legacy
  xterm and VT sequences (`CSI` and `SS3` arrows, the `CSI n ~` function and
  editing keys, modifiers as `;2` through `;8`), xterm's `modifyOtherKeys`,
  bracketed paste as `paste_start` and `paste_end`, focus in and out, and
  plain UTF-8. `feed` keeps a partial sequence across calls; a lone `ESC` is
  held rather than guessed at, `pending` shows it, and `flush` settles it on
  the caller's timeout. Whatever the parser frames but does not decode — a
  mouse report, a reply to a query — comes back whole as `Event.unhandled`.
  With `Key`, `Modifiers`, `Kind`, `KeyEvent` and `Events`.
- **Styles and colour.** `Style` (bold, dim, italic, five underline styles,
  blink, reverse, hidden, strikethrough), `Color` (default, the sixteen
  `Ansi` entries, the 256-colour palette, and `Rgb`) for foreground,
  background and underline, with `setStyle`, `resetStyle`, and `diffStyle`
  writing only what changed in one `CSI ... m`.
- **Cursor and screen.** `cursorTo`, `cursorUp`, `cursorDown`, `cursorRight`,
  `cursorLeft`, `cursorNextLine`, `cursorPrevLine`, `cursorColumn`,
  `cursorSave` and `cursorRestore` (DECSC and DECRC), `clearLine` and
  `clearScreen` with their variants, `scrollRegion` (DECSTBM) and
  `scrollRegionReset`, `scrollUp`, `scrollDown`, `insertLines` and
  `deleteLines`.
- **More questions, and their answers.** `queryDeviceAttributes` (DA1) with
  `parseDeviceAttributes`, `querySecondaryDeviceAttributes` (DA2) with
  `parseSecondaryDeviceAttributes`, `queryVersion` (XTVERSION) with
  `parseVersion`, `parseKittyKeyboardReply` for the flags query,
  `queryColor` / `setColor` / `resetColor` for OSC 10, 11 and 12 with
  `parseColorReply` reading the `rgb:` form at any channel width, and
  `parseGraphicsResponse` for the kitty graphics `APC G` reply — a parser
  only, since this package writes no graphics commands.
- **Terminfo capabilities over the wire, XTGETTCAP.** `queryCapability` and
  `queryCapabilities` ask the terminal itself for a named capability — `Co`
  for the colour count, `kend` for the bytes the End key sends — writing
  `DCS + q ST` with the names in hex. `parseCapabilityReply` reads the
  `DCS 1 + r name=value ST` answer and the `DCS 0 + r name ST` refusal,
  checks every field is an even run of hex digits, and returns a
  `CapabilityReply` whose `Capabilities` iterator yields each `Capability`
  with both halves still encoded; `decodeName` and `decodeValue` write them
  into a buffer the caller sizes from `nameLen` and `valueLen`. `KeyParser`
  frames the reply whole, as it does every other reply.
- **The palette, OSC 4 and 104.** `queryPaletteColor` asks what the user's
  theme actually put at a numbered entry — which nothing but the terminal
  knows — `setPaletteColor` changes one, and `resetPaletteColor` and
  `resetPalette` put one or all of them back. `parsePaletteReply` reads the
  answer into a `PaletteReport`, in the same `rgb:` form at any channel width
  that `parseColorReply` reads, and each of the two parsers returns null for
  the other's sequence. `palette_size` is the 256 entries OSC 4 addresses.
- **Semantic prompt marks, OSC 133.** `promptStart`, `promptEnd`,
  `commandStart` and `commandEnd` say where a prompt ended and a command's
  output began, and what the command exited on. Nothing in a stream of
  characters says which of them the user typed, so a terminal cannot scroll
  by command, fold one, or mark a failure in the margin unless the program
  tells it. `commandEnd` takes an optional exit code, because a program that
  does not have one should not report a zero.
- **Progress, OSC 9;4.** `progress` tells the terminal what fraction of the
  work is done, so it can draw it in the tab or on the taskbar: `Progress` is
  `percent`, `failed`, `warning`, `indeterminate` and `none`, with a value
  above 100 written as 100 because the protocol defines none. Only the
  program knows how far along it is, and there is no other way for it to say.
- **The rxvt mouse report** (mode 1015), read by `parseMouseRxvt` and framed
  by `KeyParser`. It is the X10 report with its three fields spelled in
  decimal, so it carries a column past the 223 the biased byte caps at; a
  terminal left in mode 1015 by something earlier sends it, and the three
  mouse parsers each return null for the other two forms.
- **Win32 input mode**, DEC private mode 9001, as `win32Input` and as a
  `KeyParser` decoder. A terminal on Windows in that mode sends every key as
  `CSI Vk ; Sc ; Uc ; Kd ; Cs ; Rc _` — the fields of a console key record —
  with all six optional and each with its documented default. The repeat
  count becomes that many events, the control-key state becomes `Modifiers`,
  and the key coming up is dropped unless `KeyParser.report_key_up` is set,
  so a caller sees the same `Key` values the kitty and legacy paths produce.
- **Console input records**, translated by `fromInputRecord` through the same
  virtual-key table. `ConsoleKeyRecord`, `ConsoleMouseRecord` and
  `ConsoleSizeRecord` declare the fields of `KEY_EVENT_RECORD`,
  `MOUSE_EVENT_RECORD` and `WINDOW_BUFFER_SIZE_RECORD`, so the translation
  compiles and is tested on every platform and nothing here imports an
  operating system API: a program reads the records with whichever API it
  likes and hands the fields over. A key record becomes a `KeyEvent`, a mouse
  record a `MouseEvent` counted from one, a size record a `Resize`, and
  everything else null.
- **Modes.** `unicodeCore` (2027), the mode that decides whether the terminal
  measures text by grapheme cluster or by codepoint.
- **`requestCursorPosition`**, which was missing beside `parseCursorPosition`.
- **`ci/linux.sh`** and `ci/linux.Dockerfile`, which run the suite on Linux in
  Docker from a machine that is not Linux.

- **How big the terminal is, asked over the wire.** `queryWindowSize` with
  `SizeQuery` writes the XTWINOPS requests for the text area in pixels or in
  characters, the screen in characters, and one character cell in pixels;
  `parseWindowSize` reads the replies into a `WindowSize`. The cell-size reply
  is what `toCells` needs and what nothing else reports. `resizeTextArea` asks
  the terminal to change size. This is the size question asked of the terminal
  rather than of the operating system, which is the only form of it that
  survives a multiplexer, a pipe, or a terminal on another machine.
- **In-band resize**, mode 2048 as `inBandResize`, with the terminal's report
  decoded as `Event.resize` carrying a `Resize`. A program learns its own size
  with no signal handler and no file descriptor to call `ioctl` on.
- **The X10 mouse report**, read by `parseMouseX10` and — more importantly —
  framed by `KeyParser`. A terminal in mode 1000 without mode 1006 sends
  these, and its three coordinate bytes are arbitrary, so a parser that
  stopped at the `M` handed them to the key decoder as three keypresses. It
  no longer does. `mouse_x10_max` is the 223-column cap that made SGR
  necessary.
- **The title stack**, `titlePush` and `titlePop` (`CSI 22 ; 2 t` and
  `CSI 23 ; 2 t`). No sequence reads a window title back, so pushing on entry
  and popping on exit is the only way to leave one as it was found.
- **`workingDirectory`** (OSC 7), which tells the terminal the current
  directory and the host it is on.
- **`autoWrap`**, DECAWM (mode 7), which a program painting the bottom-right
  cell turns off so that painting it does not scroll the screen.
- **`Style.overline`**, SGR 53 and 55, diffed like every other attribute.
- **The character-level edits**: `insertChars` (ICH), `deleteChars` (DCH),
  `eraseChars` (ECH) and `cursorRow` (VPA) — the row's counterparts to the
  line-level sequences already here.

### Changed

- Renamed from `zosc`: the package and module are `morse`; the import in a
  consumer's build.zig changes with it.
- X10 mouse reports are read, and 8-bit C1 introducers are not. Both are
  written down now, with the reason for the second.

### Fixed

- `KeyParser` framed an X10 mouse report as the three bytes `CSI M` and
  delivered the report's button and coordinates as three separate keypresses.
  The report is now framed by its length, so the key stream survives a
  terminal that was left in mode 1000 by something earlier.

## [0.1.0] - 2026-09-13

First release. Requires Zig 0.16.0.

### Added

- **Titles and hyperlinks.** `title` (OSC 2), `hyperlinkStart`,
  `hyperlinkEnd` and `hyperlink` (OSC 8, with the optional `key=value`
  parameter list).
- **Clipboard, OSC 52.** `clipboardWrite` encodes base64 three input bytes at
  a time straight into the writer, so it allocates nothing and needs no
  buffer proportional to the payload. `clipboardRequest`,
  `parseClipboardReply` and `decodeClipboard` read a reply back into a
  caller-owned buffer, with `ClipboardReply.decodedLen` giving the exact size
  in advance. `Clipboard` names the twelve selections OSC 52 addresses.
- **Notifications.** `notify` (OSC 777) and `notify9` (OSC 9).
- **Modes.** `altScreen` (1049), `bracketedPaste` (2004), `syncOutput`
  (2026), `focusEvents` (1004) and `cursorVisible` (25), each with `set(w,
  on)` and a `number`; `setMode` for any private mode not named here; and
  `Mouse` / `mouse` / `mouseOff`, which switch the six mouse reporting modes
  as one set so a program can ask for press and wheel reports without motion.
- **Kitty keyboard protocol.** `KittyFlags` as a `packed struct(u5)` of the
  five documented bits, with `kittyKeyboardPush`, `kittyKeyboardPop` and
  `kittyKeyboardQuery`.
- **Cursor shape.** `CursorShape` and `cursorShape`, DECSCUSR.
- **Queries and replies.** `queryMode` (DECRQM) with `parseModeReply`, and
  `parseCursorPosition` for the plain CPR report.
- **Mouse reports.** `encodeMouse` and `parseMouse` for SGR 1006 and pixel
  1016 reports, `Button` and `MouseEvent`, and `toCells` for converting a
  pixel report to cells.

[Unreleased]: https://github.com/pedronaugusto/morse/compare/v0.12.0...HEAD
[0.12.0]: https://github.com/pedronaugusto/morse/compare/v0.11.0...v0.12.0
[0.11.0]: https://github.com/pedronaugusto/morse/compare/v0.10.0...v0.11.0
[0.9.1]: https://github.com/pedronaugusto/morse/compare/v0.9.0...v0.9.1
[0.9.0]: https://github.com/pedronaugusto/morse/compare/v0.8.6...v0.9.0
[0.8.6]: https://github.com/pedronaugusto/morse/compare/v0.8.5...v0.8.6
[0.8.5]: https://github.com/pedronaugusto/morse/compare/v0.8.3...v0.8.5
[0.8.3]: https://github.com/pedronaugusto/morse/compare/v0.8.2...v0.8.3
[0.8.2]: https://github.com/pedronaugusto/morse/compare/v0.8.1...v0.8.2
[0.8.1]: https://github.com/pedronaugusto/morse/compare/v0.8.0...v0.8.1
[0.8.0]: https://github.com/pedronaugusto/morse/compare/v0.7.0...v0.8.0
[0.7.0]: https://github.com/pedronaugusto/morse/releases/tag/v0.7.0
[0.6.0]: https://github.com/pedronaugusto/morse/releases/tag/v0.6.0
[0.5.0]: https://github.com/pedronaugusto/morse/releases/tag/v0.5.0
[0.4.0]: https://github.com/pedronaugusto/morse/releases/tag/v0.4.0
[0.3.0]: https://github.com/pedronaugusto/morse/releases/tag/v0.3.0
[0.2.0]: https://github.com/pedronaugusto/morse/releases/tag/v0.2.0
[0.1.0]: https://github.com/pedronaugusto/morse/tree/1965b1852c5c33ec0805d4e5c12eb89d5752c37f
