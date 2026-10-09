# toon

TOON (Token-Oriented Object Notation) for Zig. A compact, indentation-based text format for handing
structured data to language models: objects are `key: value` lines, and an array of uniform flat
objects collapses to one header plus comma-separated rows, so repeated keys are paid for once.

```
user:
  id: 123
  name: Ada
  tags[2]: reading,gaming
items[2]{sku,qty,price}:
  A1,2,9.99
  B2,1,14.5
```

Zig 0.16, no dependencies.

## Use

`build.zig.zon`:

```zig
.dependencies = .{
    .toon = .{ .url = "git+https://github.com/jaenster/toon#<commit>", .hash = "..." },
},
```

`build.zig`:

```zig
const toon = b.dependency("toon", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("toon", toon.module("toon"));
```

```zig
const toon = @import("toon");

// any Zig value, by comptime reflection
const text = try toon.encodeAlloc(alloc, .{ .id = 1, .tags = &.{ "a", "b" } }, .{});
defer alloc.free(text);

// a std.json.Value
const text2 = try toon.encodeValueAlloc(alloc, json_value, .{ .delimiter = .tab });

// to a writer
try toon.encodeTo(writer, alloc, my_struct, .{});

// and back (all allocations go to the arena)
const value = try toon.decode(arena, text, .{});
```

### What reflection maps

- structs: objects, fields in declaration order (`void` fields skipped; a `toonValue(arena)` method overrides)
- tagged unions: a one-key object `{ tag: payload }`
- enums and errors: their name; optionals: payload or `null`; `void`: `null`
- `[]const u8` and `[N]u8`: strings; other slices and arrays: arrays
- integers beyond `i64`: written as exact decimal text

### Options

|Option|Default|Meaning|
|-|-|-|
|`indent`|`2`|spaces per level|
|`delimiter`|`.comma`|`.comma`, `.tab` or `.pipe`; a non-comma delimiter is announced in the bracket (`[3\|]`)|
|`length_marker`|`false`|`[#3]` instead of `[3]`|
|`max_bytes`|`null`|cut arrays at a row boundary past this size; the count reflects the rows kept and a final `truncated: true` is added|

## Format notes

- Arrays: primitives inline (`tags[3]: a,b,c`), uniform flat objects tabular (`items[2]{a,b}:` plus rows),
  anything else a `- ` list. An object list item puts its first field on the hyphen line and aligns
  the rest under it.
- Strings are bare unless they would be misread: empty, padded with spaces, containing the delimiter,
  a comma, colon, quote, backslash, bracket, brace or control character, starting with `- `, or
  looking like a number, `true`, `false` or `null`. Escapes: `\\ \" \n \r \t`. Any other control
  byte is written as a space.
- Keys are bare when they match `[A-Za-z_][A-Za-z0-9_]*`, quoted otherwise (dotted keys too).
- Numbers are canonical decimal: no exponent, `-0` is `0`, `NaN` and infinities are `null`.
- No key folding: a single-key nested object stays nested.

## Scope

The encoder follows the format's rules for objects, arrays, quoting, delimiters and length markers.
The decoder reads what the encoder writes, strictly (declared lengths must match, indentation must
be a multiple of `indent`), and exists so the encoder is checked by round trip. It is not a lenient
reader of arbitrary TOON from other producers: no path expansion, no inline-object forms beyond what
this encoder emits.

## Test

`zig build test`: the format's worked examples, every option, the reflection mapping, and a seeded
round-trip fuzz over generated values with every delimiter.

## License

MIT
