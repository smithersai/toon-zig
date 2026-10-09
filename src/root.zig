//! TOON (Token-Oriented Object Notation) for Zig: a compact, indentation-based text format for
//! feeding structured data to language models. Objects are `key: value` lines, uniform arrays of
//! flat objects collapse to a header plus comma-separated rows, so repeated keys are paid for once.
//!
//!     const toon = @import("toon");
//!     const text = try toon.encodeAlloc(alloc, .{ .id = 1, .tags = &.{ "a", "b" } }, .{});
//!     defer alloc.free(text);
//!     // id: 1
//!     // tags[2]: a,b
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Value = std.json.Value;
pub const Options = @import("shared.zig").Options;
pub const Delimiter = @import("shared.zig").Delimiter;
pub const DecodeError = @import("decode.zig").Error;
pub const jsonEql = @import("decode.zig").jsonEql;
pub const toValue = @import("reflect.zig").toValue;

/// Encode a `std.json.Value`. The caller owns the result.
pub fn encodeValueAlloc(alloc: Allocator, value: Value, opts: Options) Allocator.Error![]u8 {
    return @import("encode.zig").encode(alloc, value, opts);
}

/// Encode any Zig value (see `toValue` for the mapping). The caller owns the result.
pub fn encodeAlloc(alloc: Allocator, v: anytype, opts: Options) Allocator.Error![]u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const value = try toValue(arena.allocator(), v);
    return encodeValueAlloc(alloc, value, opts);
}

/// Encode a `std.json.Value` to a writer.
pub fn encodeValueTo(w: *std.Io.Writer, alloc: Allocator, value: Value, opts: Options) (Allocator.Error || std.Io.Writer.Error)!void {
    const text = try encodeValueAlloc(alloc, value, opts);
    defer alloc.free(text);
    try w.writeAll(text);
}

/// Encode any Zig value to a writer.
pub fn encodeTo(w: *std.Io.Writer, alloc: Allocator, v: anytype, opts: Options) (Allocator.Error || std.Io.Writer.Error)!void {
    const text = try encodeAlloc(alloc, v, opts);
    defer alloc.free(text);
    try w.writeAll(text);
}

/// Decode TOON text into a `std.json.Value`. All allocations go to `arena`; free it whole.
pub fn decode(arena: Allocator, text: []const u8, opts: Options) DecodeError!Value {
    return @import("decode.zig").decode(arena, text, opts);
}

test {
    _ = @import("tests.zig");
}
