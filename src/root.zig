//! TOON (Token-Oriented Object Notation) for Zig: a line-oriented, indentation-based text format
//! for structured data fed to language models. Objects are `key: value` lines; arrays of uniform
//! objects collapse to a header plus delimiter-separated rows, so repeated keys are paid for once.
//!
//! Implements toon-spec 4.4 (https://github.com/toon-format/spec): the encoder and a strict
//! decoder with the spec's non-strict recoveries, checked against the spec's conformance fixtures.
//!
//! Set EncodeOptions.npm_v2 for @toon-format/toon 2.3.1 output.
//! The decoder always uses the 4.4 grammar.
//!
//!     const toon = @import("toon");
//!     const text = try toon.encodeAlloc(alloc, .{ .id = 1, .tags = &.{ "a", "b" } }, .{});
//!     defer alloc.free(text);
//!     // id: 1
//!     // tags[2]: a,b
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const spec_version = "4.4";

pub const Value = std.json.Value;
pub const EncodeOptions = @import("shared.zig").EncodeOptions;
pub const DecodeOptions = @import("shared.zig").DecodeOptions;
pub const Delimiter = @import("shared.zig").Delimiter;
pub const Diagnostic = @import("shared.zig").Diagnostic;
pub const EncodeError = @import("encode.zig").EncodeError;
pub const DecodeError = @import("shared.zig").DecodeError;
pub const toValue = @import("reflect.zig").toValue;

/// Encode a `std.json.Value`. The caller owns the result. Errors if a string or key is not
/// well-formed UTF-8 (the spec's unpaired-surrogate rule).
pub fn encodeValueAlloc(alloc: Allocator, value: Value, opts: EncodeOptions) EncodeError![]u8 {
    return @import("encode.zig").encode(alloc, value, opts);
}

/// Encode any Zig value (see `toValue` for the mapping). The caller owns the result.
pub fn encodeAlloc(alloc: Allocator, v: anytype, opts: EncodeOptions) EncodeError![]u8 {
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const value = try toValue(arena.allocator(), v);
    return encodeValueAlloc(alloc, value, opts);
}

/// Encode a `std.json.Value` to a writer.
pub fn encodeValueTo(w: *std.Io.Writer, alloc: Allocator, value: Value, opts: EncodeOptions) (EncodeError || std.Io.Writer.Error)!void {
    const text = try encodeValueAlloc(alloc, value, opts);
    defer alloc.free(text);
    try w.writeAll(text);
}

/// Encode any Zig value to a writer.
pub fn encodeTo(w: *std.Io.Writer, alloc: Allocator, v: anytype, opts: EncodeOptions) (EncodeError || std.Io.Writer.Error)!void {
    const text = try encodeAlloc(alloc, v, opts);
    defer alloc.free(text);
    try w.writeAll(text);
}

/// Decode TOON text. Keep both the input and arena alive while using the result.
/// Use `decodeDiag` for a line number and an explanation of syntax errors.
pub fn decode(arena: Allocator, text: []const u8, opts: DecodeOptions) DecodeError!Value {
    return @import("decode.zig").decode(arena, text, opts, null);
}

pub fn decodeDiag(arena: Allocator, text: []const u8, opts: DecodeOptions, diag: *Diagnostic) DecodeError!Value {
    return @import("decode.zig").decode(arena, text, opts, diag);
}

/// Equality under the spec's JSON data model: numbers by value (3 equals 3.0, -0 equals 0),
/// objects by the same ordered key sequence.
pub fn eql(a: Value, b: Value) bool {
    switch (a) {
        .null => return b == .null,
        .bool => |x| return b == .bool and b.bool == x,
        .string => |x| return b == .string and std.mem.eql(u8, x, b.string),
        .integer, .float, .number_string => {
            const x = num(a) orelse return false;
            const y = num(b) orelse return false;
            return x == y;
        },
        .array => |x| {
            if (b != .array or b.array.items.len != x.items.len) return false;
            for (x.items, b.array.items) |p, q| if (!eql(p, q)) return false;
            return true;
        },
        .object => |x| {
            if (b != .object or b.object.count() != x.count()) return false;
            for (x.keys(), x.values(), b.object.keys(), b.object.values()) |ka, va, kb, vb| {
                if (!std.mem.eql(u8, ka, kb) or !eql(va, vb)) return false;
            }
            return true;
        },
    }
}

// Use a common comparison type wide enough for every i64 and f64.
// Converting integers to f64 first collapses adjacent values above 2^53.
fn num(v: Value) ?f128 {
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| blk: {
            if (std.fmt.parseInt(i64, s, 10)) |i| break :blk @floatFromInt(i) else |_| {}
            const parsed = std.fmt.parseFloat(f64, s) catch return null;
            break :blk parsed;
        },
        else => null,
    };
}

test {
    _ = @import("number.zig");
    _ = @import("unit_tests.zig");
}
