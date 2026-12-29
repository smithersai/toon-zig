//! Zig values to `std.json.Value`, by comptime reflection, so any struct, slice, optional, enum or
//! tagged union encodes without going through JSON text.
const std = @import("std");
const Value = std.json.Value;
const Allocator = std.mem.Allocator;

/// Build a `Value` tree for `v` in `arena`. Strings are referenced, not copied.
///
/// - structs become objects, fields in declaration order; tuples become arrays
/// - tagged unions become a one-key object `{ tag: payload }`
/// - enums become their tag name; error values their error name
/// - optionals are the payload or null; `void` is null
/// - `[]const u8` and `[N]u8` are strings; other slices and arrays are arrays
pub fn toValue(arena: Allocator, v: anytype) Allocator.Error!Value {
    const T = @TypeOf(v);
    if (T == Value) return v;
    switch (@typeInfo(T)) {
        .null, .void, .undefined => return .null,
        .bool => return .{ .bool = v },
        .int, .comptime_int => {
            if (std.math.cast(i64, v)) |i| return .{ .integer = i };
            return .{ .number_string = try std.fmt.allocPrint(arena, "{d}", .{v}) };
        },
        .comptime_float => return .{ .float = v },
        .float => return .{ .float = @floatCast(v) },
        .optional => return if (v) |p| toValue(arena, p) else .null,
        .@"enum" => return .{ .string = @tagName(v) },
        .enum_literal => return .{ .string = @tagName(v) },
        .error_set => return .{ .string = @errorName(v) },
        .error_union => return if (v) |p| toValue(arena, p) else |e| .{ .string = @errorName(e) },
        .array => |a| {
            if (a.child == u8) return .{ .string = try arena.dupe(u8, &v) };
            return sliceValue(arena, &v);
        },
        .vector => |vec| {
            const arr: [vec.len]vec.child = v;
            return sliceValue(arena, &arr);
        },
        .pointer => |p| switch (p.size) {
            .one => return toValue(arena, v.*),
            .slice => {
                if (p.child == u8) return .{ .string = v };
                return sliceValue(arena, v);
            },
            else => @compileError("toon: cannot encode " ++ @typeName(T)),
        },
        .@"struct" => |s| {
            if (@hasDecl(T, "toonValue")) return v.toonValue(arena);
            if (s.is_tuple) {
                var arr = std.json.Array.init(arena);
                try arr.ensureTotalCapacity(s.field_names.len);
                inline for (s.field_names) |name| arr.appendAssumeCapacity(try toValue(arena, @field(v, name)));
                return .{ .array = arr };
            }
            var obj = std.json.ObjectMap.empty;
            inline for (s.field_names, s.field_types) |name, field_type| {
                if (field_type == void) continue;
                try obj.put(arena, name, try toValue(arena, @field(v, name)));
            }
            return .{ .object = obj };
        },
        .@"union" => |u| {
            if (u.tag_type == null) @compileError("toon: untagged union " ++ @typeName(T));
            var obj = std.json.ObjectMap.empty;
            switch (v) {
                inline else => |payload, tag| try obj.put(arena, @tagName(tag), try toValue(arena, payload)),
            }
            return .{ .object = obj };
        },
        else => @compileError("toon: cannot encode " ++ @typeName(T)),
    }
}

fn sliceValue(arena: Allocator, items: anytype) Allocator.Error!Value {
    var arr = std.json.Array.init(arena);
    try arr.ensureTotalCapacity(items.len);
    for (items) |it| arr.appendAssumeCapacity(try toValue(arena, it));
    return .{ .array = arr };
}
