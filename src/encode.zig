//! The TOON encoder. Works on `std.json.Value`; `reflect.zig` turns arbitrary Zig values into one.
const std = @import("std");
const Value = std.json.Value;
const Allocator = std.mem.Allocator;
const shared = @import("shared.zig");
const Options = shared.Options;

pub const Error = Allocator.Error;

/// Encode `value`. The caller owns the returned bytes.
pub fn encode(alloc: Allocator, value: Value, opts: Options) Error![]u8 {
    var e = Encoder{ .alloc = alloc, .opts = opts };
    errdefer e.out.deinit(alloc);
    switch (value) {
        .object => |o| {
            try e.fields(&e.out, o, 0, null);
            if (e.truncated) try e.out.appendSlice(alloc, "truncated: true\n");
        },
        .array => |a| {
            try e.array(&e.out, null, a.items, 0, null);
            if (e.truncated) try e.out.appendSlice(alloc, "truncated: true\n");
        },
        else => {
            try e.primitive(&e.out, value);
            try e.out.append(alloc, '\n');
        },
    }
    return e.out.toOwnedSlice(alloc);
}

const Encoder = struct {
    alloc: Allocator,
    opts: Options,
    out: std.ArrayList(u8) = .empty,
    truncated: bool = false,

    fn delim(self: *const Encoder) u8 {
        return self.opts.delimiter.char();
    }

    fn pad(self: *Encoder, w: *std.ArrayList(u8), level: usize, lead: ?[]const u8) Error!void {
        if (lead) |l| return w.appendSlice(self.alloc, l);
        try w.appendNTimes(self.alloc, ' ', level * self.opts.indent);
    }

    fn fields(self: *Encoder, w: *std.ArrayList(u8), obj: std.json.ObjectMap, level: usize, first_lead: ?[]const u8) Error!void {
        var it = obj.iterator();
        var first = true;
        while (it.next()) |kv| {
            try self.field(w, kv.key_ptr.*, kv.value_ptr.*, level, if (first) first_lead else null);
            first = false;
        }
    }

    fn field(self: *Encoder, w: *std.ArrayList(u8), key: []const u8, v: Value, level: usize, lead: ?[]const u8) Error!void {
        switch (v) {
            .array => |a| return self.array(w, key, a.items, level, lead),
            .object => |o| {
                try self.pad(w, level, lead);
                try self.writeKey(w, key);
                try w.appendSlice(self.alloc, ":\n");
                try self.fields(w, o, level + 1, null);
            },
            else => {
                try self.pad(w, level, lead);
                try self.writeKey(w, key);
                try w.appendSlice(self.alloc, ": ");
                try self.primitive(w, v);
                try w.append(self.alloc, '\n');
            },
        }
    }

    fn bracket(self: *Encoder, w: *std.ArrayList(u8), n: usize) Error!void {
        try w.append(self.alloc, '[');
        if (self.opts.length_marker) try w.append(self.alloc, '#');
        try w.print(self.alloc, "{d}", .{n});
        switch (self.opts.delimiter) {
            .comma => {},
            .tab => try w.append(self.alloc, '\t'),
            .pipe => try w.append(self.alloc, '|'),
        }
        try w.append(self.alloc, ']');
    }

    fn array(self: *Encoder, w: *std.ArrayList(u8), key: ?[]const u8, items: []const Value, level: usize, lead: ?[]const u8) Error!void {
        if (items.len == 0) {
            try self.pad(w, level, lead);
            if (key) |k| try self.writeKey(w, k);
            try self.bracket(w, 0);
            try w.appendSlice(self.alloc, ":\n");
            return;
        }
        var all_prim = true;
        for (items) |it| switch (it) {
            .array, .object => {
                all_prim = false;
                break;
            },
            else => {},
        };
        if (all_prim) {
            try self.pad(w, level, lead);
            if (key) |k| try self.writeKey(w, k);
            try self.bracket(w, items.len);
            try w.appendSlice(self.alloc, ": ");
            for (items, 0..) |it, i| {
                if (i > 0) try w.append(self.alloc, self.delim());
                try self.primitive(w, it);
            }
            try w.append(self.alloc, '\n');
            return;
        }
        const cols = try self.tabularColumns(items);
        defer if (cols) |c| self.alloc.free(c);
        // Rows are rendered first so a cut at a row boundary can write an honest count.
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(self.alloc);
        var ends: std.ArrayList(usize) = .empty;
        defer ends.deinit(self.alloc);
        for (items) |it| {
            if (cols) |c| {
                try body.appendNTimes(self.alloc, ' ', (level + 1) * self.opts.indent);
                for (c, 0..) |name, i| {
                    if (i > 0) try body.append(self.alloc, self.delim());
                    try self.primitive(&body, it.object.get(name).?);
                }
                try body.append(self.alloc, '\n');
            } else {
                try self.listItem(&body, it, level + 1);
            }
            try ends.append(self.alloc, body.items.len);
        }
        var keep: usize = items.len;
        if (self.opts.max_bytes) |limit| if (w == &self.out) {
            var hdr: usize = 64 + (if (key) |k| k.len else 0);
            if (cols) |c| for (c) |name| {
                hdr += name.len + 3;
            };
            while (keep > 1 and self.out.items.len + hdr + ends.items[keep - 1] > limit) keep -= 1;
            if (keep < items.len) self.truncated = true;
        };
        try self.pad(w, level, lead);
        if (key) |k| try self.writeKey(w, k);
        try self.bracket(w, keep);
        if (cols) |c| {
            try w.append(self.alloc, '{');
            for (c, 0..) |name, i| {
                if (i > 0) try w.append(self.alloc, self.delim());
                try self.writeKey(w, name);
            }
            try w.append(self.alloc, '}');
        }
        try w.appendSlice(self.alloc, ":\n");
        try w.appendSlice(self.alloc, body.items[0..ends.items[keep - 1]]);
    }

    /// Column names when every element is a non-empty object with the same keys and only
    /// primitive values, in the first object's key order.
    fn tabularColumns(self: *Encoder, items: []const Value) Error!?[][]const u8 {
        if (items.len == 0 or items[0] != .object) return null;
        const first = items[0].object;
        const n = first.count();
        if (n == 0) return null;
        for (items) |it| {
            if (it != .object) return null;
            const o = it.object;
            if (o.count() != n) return null;
            var kit = first.iterator();
            while (kit.next()) |kv| {
                const other = o.get(kv.key_ptr.*) orelse return null;
                switch (other) {
                    .array, .object => return null,
                    else => {},
                }
            }
        }
        const names = try self.alloc.alloc([]const u8, n);
        var i: usize = 0;
        var kit = first.iterator();
        while (kit.next()) |kv| : (i += 1) names[i] = kv.key_ptr.*;
        return names;
    }

    fn listItem(self: *Encoder, w: *std.ArrayList(u8), it: Value, level: usize) Error!void {
        var lead: std.ArrayList(u8) = .empty;
        defer lead.deinit(self.alloc);
        try lead.appendNTimes(self.alloc, ' ', level * self.opts.indent);
        switch (it) {
            .object => |o| {
                if (o.count() == 0) {
                    try w.appendSlice(self.alloc, lead.items);
                    try w.appendSlice(self.alloc, "-\n");
                    return;
                }
                try lead.appendSlice(self.alloc, "- ");
                try self.fields(w, o, level + 1, lead.items);
            },
            .array => |a| {
                try lead.appendSlice(self.alloc, "- ");
                try self.array(w, null, a.items, level + 1, lead.items);
            },
            else => {
                try w.appendSlice(self.alloc, lead.items);
                try w.appendSlice(self.alloc, "- ");
                try self.primitive(w, it);
                try w.append(self.alloc, '\n');
            },
        }
    }

    fn writeKey(self: *Encoder, w: *std.ArrayList(u8), k: []const u8) Error!void {
        if (shared.isIdentifier(k)) return w.appendSlice(self.alloc, k);
        try self.quoted(w, k);
    }

    fn primitive(self: *Encoder, w: *std.ArrayList(u8), v: Value) Error!void {
        switch (v) {
            .null => try w.appendSlice(self.alloc, "null"),
            .bool => |b| try w.appendSlice(self.alloc, if (b) "true" else "false"),
            .integer => |i| try w.print(self.alloc, "{d}", .{i}),
            .float => |f| try self.float(w, f),
            .number_string => |s| {
                if (shared.isNumberLike(s) and std.mem.indexOfAny(u8, s, "eE") == null) {
                    try w.appendSlice(self.alloc, s);
                } else {
                    const f = std.fmt.parseFloat(f64, s) catch return w.appendSlice(self.alloc, "null");
                    try self.float(w, f);
                }
            },
            .string => |s| {
                if (shared.needsQuote(s, self.delim())) return self.quoted(w, s);
                try w.appendSlice(self.alloc, s);
            },
            .array, .object => unreachable,
        }
    }

    fn float(self: *Encoder, w: *std.ArrayList(u8), f: f64) Error!void {
        if (std.math.isNan(f) or std.math.isInf(f)) return w.appendSlice(self.alloc, "null");
        if (f == 0) return w.append(self.alloc, '0'); // also folds -0
        try w.print(self.alloc, "{d}", .{f});
    }

    fn quoted(self: *Encoder, w: *std.ArrayList(u8), s: []const u8) Error!void {
        try w.append(self.alloc, '"');
        for (s) |c| switch (c) {
            '\\' => try w.appendSlice(self.alloc, "\\\\"),
            '"' => try w.appendSlice(self.alloc, "\\\""),
            '\n' => try w.appendSlice(self.alloc, "\\n"),
            '\r' => try w.appendSlice(self.alloc, "\\r"),
            '\t' => try w.appendSlice(self.alloc, "\\t"),
            // The format has no other escapes; a stray control byte becomes a space.
            0...8, 11, 12, 14...31, 127 => try w.append(self.alloc, ' '),
            else => try w.append(self.alloc, c),
        };
        try w.append(self.alloc, '"');
    }
};
