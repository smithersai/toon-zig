# toon-zig

Encode Zig and JSON values as Token-Oriented Object Notation (TOON) and
decode TOON 4.4 documents. Uniform records can share a header instead of
repeating the same keys on every row.

This is the Smithers fork of [jaenster/toon](https://github.com/jaenster/toon/tree/b4c498811f10c152f0c00e859221219c613a3b34).
It keeps the 4.4 format by default and adds an encoder option for consumers
of [@toon-format/toon 2.3.1](https://www.npmjs.com/package/@toon-format/toon/v/2.3.1).

The first Zig build with an empty cache can take a couple of minutes.

## Try the encoder

Use Git and Zig 0.17.1 on Linux x86-64 with a writable Zig cache. The
library and native tests need no external packages or services after cloning.

```sh
git clone https://github.com/smithersai/toon-zig.git
cd toon-zig
zig build example
zig build test --summary all
```

The [example](examples/demo.zig) selects the npm encoder and prints the
following three lines to standard error. The tests exercise both the
native API and the upstream [4.4 fixtures](test/fixtures/SOURCE).

```text
[2]{name,done}:
  build,true
  #review,false
```

`toon.eql` compares signed 64-bit integers exactly. A floating-point input
may have lost precision before reaching the library. The npm encoder still
rounds numbers to the JavaScript representation.

## Use the default format from a consumer

Create a new directory beside `toon-zig`, enter it and run `zig init`.
Add the following entry inside `.dependencies` in `build.zig.zon`.

```zig
.toon = .{ .path = "../toon-zig" },
```

After the declaration of `exe` in `build.zig`, add the module.

```zig
const dep = b.dependency("toon", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("toon", dep.module("toon"));
```

Replace `src/main.zig` with this program.

```zig
const std = @import("std");
const toon = @import("toon");

pub fn main(init: std.process.Init) !void {
    const text = try toon.encodeAlloc(init.gpa, .{ .name = "test", .done = true }, .{});
    defer init.gpa.free(text);
    const value = try toon.decode(init.arena.allocator(), text, .{});
    if (!value.object.get("done").?.bool) return error.MissingResult;
    std.debug.print("{s}\n", .{text});
}
```

Run `zig build run`. The result on standard error should be

```text
name: test
done: true
```

If the module cannot be found, check the sibling directory name and the
two occurrences of `"toon"` on the import line. If reflection fails to
compile, check `zig version` before changing the example.

## Choose the wire format

| Setting | TOON 4.4 (default) | `.npm_v2 = true` |
|---|---|---|
| Uniform nested records | May share nested table headers | Use list form |
| Object keyed by record ID | May use a keyed table | Preserve ordinary object keys |
| Leading hash and positive sign | Quote strings such as `#review` and `+123` | These can be bare |
| Numbers | Preserve signed 64-bit integers | Use JavaScript binary64 number formatting |

Use the npm option for output going to a 2.3.1 consumer. The compatibility
tests compare default npm encoding of JSON inputs, including whitespace
and quoting. The Zig decoder always reads 4.4. A bare leading hash can
start a comment in that grammar. Use the default encoder when reading the
document back with this library. Put large identifiers in strings to
preserve their digits across JavaScript and Zig. Values outside the signed
64-bit range use floating-point formatting even in the default mode.

## API and ownership

- `encodeAlloc` accepts Zig data. Struct fields keep declaration order.
  Tuples and non-byte slices become arrays. Byte slices and byte arrays
  become strings. See [the mapping](src/reflect.zig) for optional values,
  enums, tagged unions and `toonValue`.
- `encodeValueAlloc` accepts `std.json.Value`. Both allocating encoders
  return UTF-8 without a final newline. Free the result with the allocator
  you supplied. `encodeTo` and `encodeValueTo` write the result to a writer
  and free their temporary buffer.
- `decode` and `decodeDiag` return a `std.json.Value`. Keep the input
  bytes and the arena alive while reading it. Free the arena as a unit.
  Pass a `*toon.Diagnostic` to `decodeDiag` for a message and one-based
  line number. Zero means the failure has no source line.
- Both directions use `.indent_size = 2` by default. Pass the same
  positive value to both. Zero returns `error.InvalidIndent`. Malformed
  UTF-8 returns `error.InvalidUtf8`. Encoding supports `.delimiter` values
  `.comma`, `.tab` and `.pipe`. The decoder reads the delimiter from
  each header. Its defaults are `.strict = true` and `.max_depth = 256`.
  Invalid syntax returns `error.Syntax`. See [the options](src/shared.zig)
  for the recoveries available with strict mode disabled.

## Verify compatibility

For the optional npm comparison, use Node 24.22.2 and npm with registry
access from the library root.

```sh
zig fmt --check build.zig build.zig.zon src examples test
zig build test -Doptimize=ReleaseSafe --summary all
npm ci --prefix test --ignore-scripts --no-audit --no-fund
zig build parity
```

The [comparison runner](test/parity.mjs) checks each document against the
pinned npm encoder. It fails on a different byte sequence or result count.

## Upgrade and rollback

This is the first Smithers version. The fork has its own package fingerprint.
If switching from upstream, record the old revision and dependency hash,
update the dependency source and pin together, then compare representative
documents with the 4.4 defaults before enabling the npm option. Callers
with exhaustive error switches should handle `InvalidIndent`. No stored
data is migrated. Restore the old dependency and compiler pins to roll back.
Remove only your disposable checkout and example project for cleanup.

See the [changelog](CHANGELOG.md), [MIT license](LICENSE) and
[fixture license](test/fixtures/LICENSE).
