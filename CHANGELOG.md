# Changelog

## Unreleased

- Compare signed 64-bit integers exactly in `eql`, even when comparing with a float.
  Previously, 9007199254740992 and 9007199254740993 compared equal.

## 0.1.1

First Smithers package, based on jaenster/toon at b4c4988.

- Support Zig 0.17.1 reflection for structs, tuples and large integer literals.
- Keep TOON 4.4 as the default and offer opt-in npm 2.3.1 encoding for JSON
  consumers. This option affects record layout, quoting and number formatting.
- Reject zero indentation with `error.InvalidIndent` in both directions.
  Handle this error in exhaustive switches. The old decoder could divide by zero.
- Include a runnable example, the upstream conformance fixtures and a pinned
  comparison against the npm encoder.

See [upgrade and rollback](README.md#upgrade-and-rollback) before changing a pin.
