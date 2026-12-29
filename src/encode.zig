//! The TOON encoder over `std.json.Value`: object, tabular, keyed tabular, inline and list forms
//! chosen from the value's shape, as SPEC.md section 9 requires. No trailing newline, no blank
//! lines, no trailing spaces.
const std = @import("std");
const Value = std.json.Value;
const ObjectMap = std.json.ObjectMap;
const Allocator = std.mem.Allocator;
const shared = @import("shared.zig");
const number = @import("number.zig");

pub const EncodeError = error{ InvalidUtf8, InvalidIndent } || Allocator.Error;

const FieldNode = struct { name: []const u8, children: ?[]const FieldNode = null };

/// Encode `value`; the caller owns the result.
pub fn encode(gpa: Allocator, value: Value, opts: shared.EncodeOptions) EncodeError![]u8 {
    if (opts.indent_size == 0) return error.InvalidIndent;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var e = Encoder{ .a = arena_state.allocator(), .opts = opts, .delim = opts.delimiter.char() };
    try e.validate(value);
    try e.rootValue(value);
    return gpa.dupe(u8, e.out.items);
}

const Encoder = struct {
    a: Allocator,
    opts: shared.EncodeOptions,
    delim: u8,
    out: std.ArrayList(u8) = .empty,
    lines: usize = 0,

    // Strings and keys must be well-formed UTF-8: the analogue of the spec's unpaired-surrogate error.
    fn validate(self: *Encoder, v: Value) EncodeError!void {
        switch (v) {
            .string => |s| if (!std.unicode.utf8ValidateSlice(s)) return error.InvalidUtf8,
            .array => |arr| for (arr.items) |it| try self.validate(it),
            .object => |o| {
                var it = o.iterator();
                while (it.next()) |kv| {
                    if (!std.unicode.utf8ValidateSlice(kv.key_ptr.*)) return error.InvalidUtf8;
                    try self.validate(kv.value_ptr.*);
                }
            },
            else => {},
        }
    }

    /// Start a new line at `depth`; the caller appends the content.
    fn begin(self: *Encoder, depth: usize) Allocator.Error!void {
        if (self.lines > 0) try self.out.append(self.a, '\n');
        self.lines += 1;
        try self.out.appendNTimes(self.a, ' ', depth * self.opts.indent_size);
    }

    fn put(self: *Encoder, s: []const u8) Allocator.Error!void {
        try self.out.appendSlice(self.a, s);
    }

    // classification

    fn isPrimitive(v: Value) bool {
        return switch (v) {
            .array, .object => false,
            else => true,
        };
    }
    fn isEmptyObject(v: Value) bool {
        return v == .object and v.object.count() == 0;
    }
    fn arrayOfPrimitives(items: []const Value) bool {
        for (items) |it| if (!isPrimitive(it)) return false;
        return true;
    }
    fn arrayOfArrays(items: []const Value) bool {
        for (items) |it| if (it != .array) return false;
        return true;
    }
    fn arrayOfObjects(items: []const Value) bool {
        for (items) |it| if (it != .object) return false;
        return true;
    }

    // primitives and keys

    fn primitive(self: *Encoder, v: Value) Allocator.Error!void {
        switch (v) {
            .null => try self.put("null"),
            .bool => |b| try self.put(if (b) "true" else "false"),
            // JS consumers read JSON numbers as binary64. In the default
            // format preserve every digit of a native signed integer.
            .integer => |i| if (self.opts.npm_v2)
                try self.float(@floatFromInt(i))
            else
                try self.out.print(self.a, "{d}", .{i}),
            .float => |f| try self.float(f),
            .number_string => |s| {
                const f = std.fmt.parseFloat(f64, s) catch return self.put("null");
                try self.float(f);
            },
            .string => |s| try self.string(s),
            .array, .object => unreachable,
        }
    }

    fn float(self: *Encoder, f: f64) Allocator.Error!void {
        if (!std.math.isFinite(f)) return self.put("null");
        if (f == 0) return self.put("0"); // also folds -0
        try number.appendFloat(&self.out, self.a, f);
    }

    fn string(self: *Encoder, s: []const u8) Allocator.Error!void {
        if (shared.isSafeUnquotedFor(s, self.delim, self.opts.npm_v2)) return self.put(s);
        try self.quoted(s);
    }

    fn quoted(self: *Encoder, s: []const u8) Allocator.Error!void {
        try self.out.append(self.a, '"');
        try shared.appendEscaped(&self.out, self.a, s);
        try self.out.append(self.a, '"');
    }

    fn key(self: *Encoder, k: []const u8) Allocator.Error!void {
        if (shared.isValidUnquotedKey(k)) return self.put(k);
        try self.quoted(k);
    }

    fn joinPrimitives(self: *Encoder, values: []const Value) Allocator.Error!void {
        for (values, 0..) |v, i| {
            if (i > 0) try self.out.append(self.a, self.delim);
            try self.primitive(v);
        }
    }

    // headers

    fn header(self: *Encoder, key_opt: ?[]const u8, length: usize, fields: ?[]const FieldNode, keyed: bool) Allocator.Error!void {
        if (key_opt) |k| try self.key(k);
        try self.out.print(self.a, "[{d}", .{length});
        if (keyed) try self.out.append(self.a, ':');
        if (self.delim != ',') try self.out.append(self.a, self.delim);
        try self.out.append(self.a, ']');
        if (fields) |f| {
            try self.out.append(self.a, '{');
            try self.fieldSegment(f);
            try self.out.append(self.a, '}');
        }
        try self.out.append(self.a, ':');
    }

    fn fieldSegment(self: *Encoder, fields: []const FieldNode) Allocator.Error!void {
        for (fields, 0..) |f, i| {
            if (i > 0) try self.out.append(self.a, self.delim);
            try self.key(f.name);
            if (f.children) |c| {
                try self.out.append(self.a, '{');
                try self.fieldSegment(c);
                try self.out.append(self.a, '}');
            }
        }
    }

    // tabular detection

    fn extractTabularFields(self: *Encoder, rows: []const Value) Allocator.Error!?[]const FieldNode {
        if (rows.len == 0) return null;
        const first = rows[0].object;
        const n = first.count();
        if (n == 0) return null;
        for (rows) |row| {
            const o = row.object;
            if (o.count() != n) return null;
            var it = first.iterator();
            while (it.next()) |kv| if (!o.contains(kv.key_ptr.*)) return null;
        }
        var nodes: std.ArrayList(FieldNode) = .empty;
        var it = first.iterator();
        while (it.next()) |kv| {
            const name = kv.key_ptr.*;
            const column = try self.a.alloc(Value, rows.len);
            for (rows, 0..) |row, i| column[i] = row.object.get(name).?;
            const node = (try self.classifyColumn(name, column)) orelse return null;
            try nodes.append(self.a, node);
        }
        return nodes.items;
    }

    fn classifyColumn(self: *Encoder, name: []const u8, values: []const Value) Allocator.Error!?FieldNode {
        if (arrayOfPrimitives(values)) return .{ .name = name };
        if (self.opts.npm_v2) return null;
        for (values) |v| if (v != .object or v.object.count() == 0) return null;
        const children = (try self.extractTabularFields(values)) orelse return null;
        return .{ .name = name, .children = children };
    }

    fn extractKeyedTabularFields(self: *Encoder, obj: ObjectMap) Allocator.Error!?[]const FieldNode {
        if (self.opts.npm_v2 or obj.count() < 2) return null;
        const vals = obj.values();
        for (vals) |v| if (v != .object or v.object.count() == 0) return null;
        return self.extractTabularFields(vals);
    }

    fn collectLeaves(self: *Encoder, row: ObjectMap, fields: []const FieldNode, leaves: *std.ArrayList(Value)) Allocator.Error!void {
        for (fields) |f| {
            const v = row.get(f.name).?;
            if (f.children) |c| {
                try self.collectLeaves(v.object, c, leaves);
            } else try leaves.append(self.a, v);
        }
    }

    fn rowLeaves(self: *Encoder, row: ObjectMap, fields: []const FieldNode) Allocator.Error![]const Value {
        var leaves: std.ArrayList(Value) = .empty;
        try self.collectLeaves(row, fields, &leaves);
        return leaves.items;
    }

    // document

    fn rootValue(self: *Encoder, v: Value) Allocator.Error!void {
        switch (v) {
            .array => |arr| try self.arrayLines(null, arr.items, 0),
            .object => |o| {
                if (try self.extractKeyedTabularFields(o)) |fields| return self.keyedObjectLines(null, o, fields, 0);
                try self.objectLines(o, 0);
            },
            else => {
                // Unquoted, a leading U+FEFF would be read as the byte-order mark and stripped.
                if (v == .string and std.mem.startsWith(u8, v.string, "\u{feff}")) {
                    try self.begin(0);
                    return self.quoted(v.string);
                }
                const before = self.out.items.len;
                try self.begin(0);
                try self.primitive(v);
                _ = before;
            },
        }
    }

    fn objectLines(self: *Encoder, o: ObjectMap, depth: usize) Allocator.Error!void {
        var it = o.iterator();
        while (it.next()) |kv| try self.keyValueLines(kv.key_ptr.*, kv.value_ptr.*, depth);
    }

    fn keyValueLines(self: *Encoder, k: []const u8, v: Value, depth: usize) Allocator.Error!void {
        switch (v) {
            .array => |arr| try self.arrayLines(k, arr.items, depth),
            .object => |o| {
                if (try self.extractKeyedTabularFields(o)) |fields| return self.keyedObjectLines(k, o, fields, depth);
                try self.begin(depth);
                try self.key(k);
                try self.put(":");
                if (o.count() > 0) try self.objectLines(o, depth + 1);
            },
            else => {
                try self.begin(depth);
                try self.key(k);
                try self.put(": ");
                try self.primitive(v);
            },
        }
    }

    fn keyedObjectLines(self: *Encoder, k: ?[]const u8, o: ObjectMap, fields: []const FieldNode, depth: usize) Allocator.Error!void {
        try self.begin(depth);
        try self.header(k, o.count(), fields, true);
        try self.keyedEntryRows(o, fields, depth + 1);
    }

    fn keyedEntryRows(self: *Encoder, o: ObjectMap, fields: []const FieldNode, depth: usize) Allocator.Error!void {
        var it = o.iterator();
        while (it.next()) |kv| {
            const leaves = try self.rowLeaves(kv.value_ptr.object, fields);
            try self.begin(depth);
            try self.key(kv.key_ptr.*);
            try self.put(": ");
            try self.joinPrimitives(leaves);
        }
    }

    fn arrayLines(self: *Encoder, k: ?[]const u8, items: []const Value, depth: usize) Allocator.Error!void {
        if (items.len == 0) {
            try self.begin(depth);
            if (k) |kk| {
                try self.key(kk);
                try self.put(": []");
            } else try self.put("[]");
            return;
        }
        if (arrayOfPrimitives(items)) {
            try self.begin(depth);
            return self.inlineArray(k, items);
        }
        if (arrayOfArrays(items)) {
            var all_prim = true;
            for (items) |it| if (!arrayOfPrimitives(it.array.items)) {
                all_prim = false;
                break;
            };
            if (all_prim) {
                try self.begin(depth);
                try self.header(k, items.len, null, false);
                for (items) |it| {
                    try self.begin(depth + 1);
                    try self.put("- ");
                    try self.inlineArray(null, it.array.items);
                }
                return;
            }
        }
        if (arrayOfObjects(items)) {
            if (try self.extractTabularFields(items)) |fields| {
                try self.begin(depth);
                try self.header(k, items.len, fields, false);
                return self.tabularRows(items, fields, depth + 1);
            }
        }
        try self.mixedArray(k, items, depth);
    }

    fn inlineArray(self: *Encoder, k: ?[]const u8, values: []const Value) Allocator.Error!void {
        try self.header(k, values.len, null, false);
        if (values.len == 0) return;
        try self.put(" ");
        try self.joinPrimitives(values);
    }

    fn tabularRows(self: *Encoder, rows: []const Value, fields: []const FieldNode, depth: usize) Allocator.Error!void {
        for (rows) |row| {
            const leaves = try self.rowLeaves(row.object, fields);
            try self.begin(depth);
            try self.joinPrimitives(leaves);
        }
    }

    fn mixedArray(self: *Encoder, k: ?[]const u8, items: []const Value, depth: usize) Allocator.Error!void {
        try self.begin(depth);
        try self.header(k, items.len, null, false);
        for (items) |it| try self.listItemValue(it, depth + 1);
    }

    fn objectAsListItem(self: *Encoder, obj: ObjectMap, depth: usize) Allocator.Error!void {
        if (obj.count() == 0) {
            try self.begin(depth);
            return self.put("-");
        }
        const keys = obj.keys();
        const vals = obj.values();
        const first_key = keys[0];
        const first = vals[0];

        if (first == .array and first.array.items.len > 0 and arrayOfObjects(first.array.items)) {
            if (try self.extractTabularFields(first.array.items)) |fields| {
                try self.begin(depth);
                try self.put("- ");
                try self.header(first_key, first.array.items.len, fields, false);
                try self.tabularRows(first.array.items, fields, depth + 2);
                return self.restFields(obj, depth + 1);
            }
        }
        if (first == .object) {
            if (try self.extractKeyedTabularFields(first.object)) |fields| {
                try self.begin(depth);
                try self.put("- ");
                try self.header(first_key, first.object.count(), fields, true);
                try self.keyedEntryRows(first.object, fields, depth + 2);
                return self.restFields(obj, depth + 1);
            }
        }

        try self.begin(depth);
        try self.put("- ");
        try self.key(first_key);
        switch (first) {
            .array => |arr| {
                if (arr.items.len == 0) {
                    try self.put(": []");
                } else if (arrayOfPrimitives(arr.items)) {
                    try self.inlineArray(null, arr.items);
                } else {
                    try self.header(null, arr.items.len, null, false);
                    for (arr.items) |it| try self.listItemValue(it, depth + 2);
                }
            },
            .object => |o| {
                try self.put(":");
                if (o.count() > 0) try self.objectLines(o, depth + 2);
            },
            else => {
                try self.put(": ");
                try self.primitive(first);
            },
        }
        try self.restFields(obj, depth + 1);
    }

    fn restFields(self: *Encoder, obj: ObjectMap, depth: usize) Allocator.Error!void {
        const keys = obj.keys();
        const vals = obj.values();
        for (keys[1..], vals[1..]) |k, v| try self.keyValueLines(k, v, depth);
    }

    fn listItemValue(self: *Encoder, v: Value, depth: usize) Allocator.Error!void {
        switch (v) {
            .array => |arr| {
                try self.begin(depth);
                try self.put("- ");
                if (arrayOfPrimitives(arr.items)) {
                    try self.inlineArray(null, arr.items);
                } else {
                    try self.header(null, arr.items.len, null, false);
                    for (arr.items) |it| try self.listItemValue(it, depth + 1);
                }
            },
            .object => |o| try self.objectAsListItem(o, depth),
            else => {
                try self.begin(depth);
                try self.put("- ");
                try self.primitive(v);
            },
        }
    }
};
