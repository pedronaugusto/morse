# Architecture

Morse writes terminal sequences and parses terminal input. The consumer module
uses Zig, its standard library and aegis: it owns no terminal, executor or event
loop. Writers take caller-owned `std.Io.Writer` storage, and stream parsers
retain partial input in caller-owned buffers. `ci/layers.zig` declares the
production module boundaries. Examples, conformance, test support and
measurement belong to the checkout and are excluded from the fetched consumer's
dependency graph.

## Value boundaries

The kitty commands and replies in `graphics` distinguish `ImageId`, `ImageNumber` and
`PlacementId`. Their raw u32 layout and zero sentinels retain the wire format;
`QueryImageId` rejects zero because probes need a correlatable identity.
`Bytes` distinguishes file sizes and offsets from image dimensions.
`Pixels`, `Cells` and signed `CellOffset` keep image geometry separate from
terminal geometry through command construction to fixed-key serialization, and
`Gap` is a duration in milliseconds.
`PlaceholderPlacement` checks the underline colour's 24-bit range at construction.
Framing and reply/event storage sizes return `ByteCount`; extraction to usize
happens when slicing or asking the allocator for bytes. These types remain in
their concern modules. The root facade reexports them one by one, except that
`graphics` and `console` are namespaces: the root exports the module itself. The production
layer graph still points downward, and aegis closes on std.

Borrowed input stays a slice with the caller's lifetime; wrapping it cannot
make storage immutable or extend that lifetime. Parsers validate syntax and
u32 overflow before importing scalar identities. The small graphics-reply
grammar is inline so callers use only the typed result fields they need.
Bounded inner indices, base64 chunks and numeric wire encoders extract raw
values only within one validated byte domain or at a fixed wire field, with no
mixed-domain arithmetic.

`ci/preflight.json` sets glint's A004 (ID, unit and integer contracts) to gate across
production, tests, benchmarks, examples, conformance and build/CI code, and Z026 (a
discarded error carries its reason) too. A zero test on a typed field compares the
type (`!p.id.eql(.fromRaw(0))`) and extracts the raw value only where it is written to
its wire key, so the gate holds with no suppression at those sites.

## Text a person writes

A colour and a key have a text form, for a theme, a table of key bindings and the help
that shows them. `Color` and `Shortcut` carry `parse`, `format` and the `text_form`
declaration a data format reads a scalar by, so each is a string wherever such a format
meets it. One spelling is written and the usual ones are read, and every value written
is read back as itself:

- A colour is written `default`, by the name of its theme slot (`red`, `bright_red`), by
  its palette index (`208`) or as `#ff8800`. A slot and the palette index of the same
  number are two values and stay two. `grey` alone is refused: some programs call slot 7
  so and others slot 8, and a guess would be a wrong colour nobody is told about.
- A `Shortcut` is a `Key` and its `Modifiers`, as `KeyEvent.matches` takes them:
  `ctrl+c`, `shift+tab`, `f5`. Every key and modifier the kitty protocol names has a
  name here, and it is the tag's: `super+left_shift`, `caps_lock+media_play`. A
  character no text shows is written by its codepoint, `U+200B`.
- A letter under a modifier is read in lower case, since `Ctrl+C` is how people write the
  key that is labelled C. The rare capital that a terminal itself reported under one is
  written by its codepoint, so it is not lost to that rule.

A refusal is an error that says what is wrong, and `fromText` says where, as a range of
the text. Whether a key went down or came up is no part of a shortcut, as it is none of
`matches`.

## Through tmux and screen

A multiplexer reads what a program writes and draws the result itself, so a picture or a
clipboard write it does not know never reaches the terminal outside. Both pass on what
stands inside a device control string: tmux behind `tmux;` with every `ESC` doubled, screen
as it is, in strings of a bounded length.

`Passthrough` is a `std.Io.Writer` that wraps what the other writers write, so there is no
second set of them. Its buffer is the caller's and holds one sequence. Nothing goes out
until a sequence is whole, and only a whole one does: a control string whose body holds
no control, or a control sequence. Text, a string cut by an `ESC`, and one the buffer
does not hold are refused by name. So bytes a stranger chose cannot end the wrapping and
begin a sequence of their own, and a wrapped string is never left open. Through a screen
only ASCII passes: in a UTF-8 window it keeps the lowest byte of each codepoint, which for
some letters is an `ESC`.

The multiplexers are listed from the program outwards, and one inside another is wrapped
from the terminal inwards. Every layer is a small state over the bytes of the one it
holds, with no buffer of its own; four may be nested, as each tmux doubles the `ESC`s
of all it carries.

## Settings of the screen

Tab stops, the side margins, insert mode, the keypad and the two resets are writers like
their neighbours, in `cursor` and `mode`. Those that move the cursor are counted in
`cost`, because a renderer weighs a tab against a move.

## Notices and the clipboard by type

Two of kitty's protocols, OSC 99 and OSC 5522, share a shape: a list of `key=value`
pairs, a `;` and a payload. `metadata.zig` reads it once for both. Each is a namespace,
`notice` and `typed_clipboard`, because each has a command, options and answers of its
own, and OSC 9, 777 and 52 stay what they are for the terminals that know only those.

Text goes out in base64, which no byte of it can leave, so a notice's body may hold a
newline and nothing has to be refused for being text. What the protocol splits on is
refused where it would change the meaning: a button's label with the separator in it,
a type with a space. An identifier is held to the protocol's alphabet. A notice always
has one: a second notice with it replaces the first, and every answer names it.

An answer borrows one slice, like the others, and `KeyParser` hands it back as a `Reply`.
The clipboard's data arrives in packets that may cut one base64 stream anywhere, or pad
each packet: `typed_clipboard.Decoder` reads both, keeping under three bytes between
packets.

## What a program is doing

OSC 7501 keeps a state where OSC 9;4 keeps a number and a notice is over once shown, so
it is a namespace of its own, `program_status`, and `progress` stays for the terminals
that know only that. A state carries what belongs to it: a percentage only at work or
held up, a need only held up, since a terminal ignores either elsewhere.

A terminal drops a whole report for one mistake in it, silently. So all of it is checked
before a byte goes out, limits included, and a text that is too long is refused, not cut:
what to leave out of a message is the program's to say. The answer to the query is read
into two sets, and borrows nothing.

## Invariants

- `KeyParser` owns no memory: `start <= end <= buffer.len`, the buffer meets
  `min_buffer`, and compaction preserves exactly the unread prefix. Iterators
  advance these bounds; pending reads and public feed/flush/reset use them.
- `Stripper` retains only an incomplete UTF-8 prefix of one to three bytes,
  in text state. Its leading byte determines a longer sequence of at most four
  bytes. Feeding and finishing cannot produce more bytes than their input plus
  the previously retained prefix; finishing restores the initial state.
- Base64 uses a 64-character alphabet and a 256-byte reverse map. Whole groups
  consume three bytes and write four characters. Decoding requires canonical
  padding and writes exactly `decodedLen` bytes, with fewer than eight residual
  bits after each character.
- Capability names and values are even-length ASCII hex, established by the
  reply parser and checked again by the decoder before indexing pairs.
- Placeholder indices fit the protocol's diacritic table; every table entry
  and the placeholder itself is a Unicode scalar, and the table covers every
  possible image-id top byte.
- SGR cost writers discard output without errors. Their counts fit the declared
  maximum sequence size, which also bounds the scratch used for style diffs.
- Escape framing starts on ESC and returns either an incomplete frame or a
  positive prefix length. The grammar has no place for a parameter byte behind
  an intermediate, nor for a private marker but straight after the `CSI`; a
  control sequence with one is framed through its final byte
  and read by nothing, as a terminal ignores it. `KeyParser` alone ends one
  sooner, at a `$` behind the number of a key, which is how rxvt sends shift.
- `Event.text`, `KeyEvent.text` and the text a writer accepts hold no C0
  control, no DEL and no C1 control. In a writer's text, a codepoint cut short
  is read a byte at a time, so a C1 byte inside it is refused.
- Writers and their cost functions share the same spelling; existing byte,
  round-trip, split-input and fuzz tests check their relationship. Packed
  mouse modes hold two 16-bit settings in 32 bits.

## Measurement

`bench/budgets.zig` owns terminal workload data, names and callbacks only.
`shakedown.bench` owns the monotonic clock, warmup, calibration, bounded batches,
samples, statistics, JSONL and comparison. Preflight's `Config.bench` owns
ReleaseFast builds, provenance, local smoke execution, interleaved A/B
processes and the shakedown module the workloads import. `benchImports` gives
them morse in the mode the benchmark builds in. Hosted CI compiles benchmarks
without timing gates.

Allocation, input construction and exact byte checks precede measurement.
Callbacks reuse buffers and perform complete workload iterations: a style pair,
a cursor move, four integer encodings, one image or a whole input stream. Parser
callbacks initialize their small state for each stream, so repeated samples
start with the same state; that initialization is included in the shared timed
callback. Assertions about decoded events run before timing. Samples for input
rows divide by bytes, not events, so batching of text does not change their
denominator.

Smoke selects a 32×32 RGBA image and 4 KiB streams; measurement selects 512×512
RGBA, 1 MiB mixed input and 128 KiB grid streams. Mixed input ends on whole
protocol pieces. Byte budgets, allocation bounds and cross-buffer event
compatibility remain count-based tests in `src/testing/work_test.zig`.

The formatter is a separate workload with the same four moves. Throughput and
sample summaries come from shakedown. No timing decides correctness, so no row
has a ceiling. The shared A/B command requires both revisions to write its
JSONL and select rows by name.
