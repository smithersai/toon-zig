//! The TOON decoder: reads what the encoder writes, in strict form (declared lengths must match,
//! indentation must be a multiple of the indent option).
const std = @import("std");
const Value = std.json.Value;
const Allocator = std.mem.Allocator;
const shared = @import("shared.zig");
const Options = shared.Options;

pub const Error = error{ Malformed, TooDeep } || Allocator.Error;

/// Decode `text`. Everything allocated lives in `arena`, so pass an arena and free it whole.
pub fn decode(arena: Allocator, text: []const u8, opts: Options) Error!Value {
    var lines: std.ArrayList(Line) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        if (raw.len == 0) continue;
        var n: usize = 0;
        while (n < raw.len and raw[n] == ' ') n += 1;
        if (n % opts.indent != 0) return error.Malformed;
        try lines.append(arena, .{ .level = n / opts.indent, .text = raw[n..] });
    }
    var d = Decoder{ .arena = arena, .lines = lines.items };
    if (d.lines.len == 0) return .{ .object = .empty };
    const first = d.lines[0].text;
    if (first[0] == '[') {
        const h = try d.header(first);
        var at: usize = 1;
        return d.arrayBody(h, 0, &at, 0);
    }
    if (!hasUnquotedColon(first)) return d.primitive(first);
    var obj = std.json.ObjectMap.empty;
    var at: usize = 0;
    try d.objectFields(&obj, 0, &at, 0);
    if (at != d.lines.len) return error.Malformed;
    return .{ .object = obj };
}

const Line = struct { level: usize, text: []const u8 };

const no_array = std.math.maxInt(usize);

const Header = struct {
    key: []const u8,
    n: usize,
    delim: u8,
    cols: ?[]const []const u8,
    rest: []const u8,
};

const Decoder = struct {
    arena: Allocator,
    lines: []const Line,

    fn objectFields(self: *Decoder, obj: *std.json.ObjectMap, level: usize, at: *usize, depth: usize) Error!void {
        if (depth > 64) return error.TooDeep;
        while (at.* < self.lines.len and self.lines[at.*].level == level) {
            const l = self.lines[at.*];
            at.* += 1;
            try self.fieldFrom(obj, l.text, level, at, depth);
        }
        if (at.* < self.lines.len and self.lines[at.*].level > level) return error.Malformed;
    }

    /// One field whose text is `text` at field level `level`; children sit one level deeper.
    fn fieldFrom(self: *Decoder, obj: *std.json.ObjectMap, text: []const u8, level: usize, at: *usize, depth: usize) Error!void {
        const h = try self.header(text);
        if (h.n == no_array) {
            if (h.rest.len == 0) {
                var child = std.json.ObjectMap.empty;
                if (at.* < self.lines.len and self.lines[at.*].level == level + 1) try self.objectFields(&child, level + 1, at, depth + 1);
                try obj.put(self.arena, h.key, .{ .object = child });
            } else {
                try obj.put(self.arena, h.key, try self.primitive(h.rest));
            }
            return;
        }
        try obj.put(self.arena, h.key, try self.arrayBody(h, level, at, depth));
    }

    fn header(self: *Decoder, text: []const u8) Error!Header {
        var i: usize = 0;
        var key: []const u8 = "";
        if (text.len > 0 and text[0] == '"') {
            const end = try shared.quotedEnd(text, 0);
            key = try self.unquote(text[0 .. end + 1]);
            i = end + 1;
        } else {
            while (i < text.len and text[i] != '[' and text[i] != ':') i += 1;
            key = text[0..i];
        }
        var n: usize = no_array;
        var delim: u8 = ',';
        var cols: ?[]const []const u8 = null;
        if (i < text.len and text[i] == '[') {
            const close = std.mem.indexOfScalarPos(u8, text, i, ']') orelse return error.Malformed;
            var inner = text[i + 1 .. close];
            if (inner.len > 0 and inner[0] == '#') inner = inner[1..];
            if (inner.len > 0 and (inner[inner.len - 1] == '\t' or inner[inner.len - 1] == '|')) {
                delim = inner[inner.len - 1];
                inner = inner[0 .. inner.len - 1];
            }
            n = std.fmt.parseInt(usize, inner, 10) catch return error.Malformed;
            i = close + 1;
            if (i < text.len and text[i] == '{') {
                const end = braceEnd(text, i) orelse return error.Malformed;
                cols = try self.splitCells(text[i + 1 .. end], delim, true);
                i = end + 1;
            }
        }
        if (i >= text.len or text[i] != ':') return error.Malformed;
        i += 1;
        var rest = text[i..];
        if (rest.len > 0 and rest[0] == ' ') rest = rest[1..];
        return .{ .key = key, .n = n, .delim = delim, .cols = cols, .rest = rest };
    }

    fn arrayBody(self: *Decoder, h: Header, level: usize, at: *usize, depth: usize) Error!Value {
        if (depth > 64) return error.TooDeep;
        var arr = std.json.Array.init(self.arena);
        if (h.n == 0) return .{ .array = arr };
        if (h.cols) |cols| {
            var r: usize = 0;
            while (r < h.n) : (r += 1) {
                if (at.* >= self.lines.len or self.lines[at.*].level != level + 1) return error.Malformed;
                const cells = try self.splitCells(self.lines[at.*].text, h.delim, false);
                at.* += 1;
                if (cells.len != cols.len) return error.Malformed;
                var o = std.json.ObjectMap.empty;
                for (cols, cells) |c, cell| try o.put(self.arena, c, try self.primitive(cell));
                try arr.append(.{ .object = o });
            }
            return .{ .array = arr };
        }
        if (h.rest.len > 0) {
            const cells = try self.splitCells(h.rest, h.delim, false);
            if (cells.len != h.n) return error.Malformed;
            for (cells) |cell| try arr.append(try self.primitive(cell));
            return .{ .array = arr };
        }
        var r: usize = 0;
        while (r < h.n) : (r += 1) {
            if (at.* >= self.lines.len or self.lines[at.*].level != level + 1) return error.Malformed;
            const l = self.lines[at.*];
            at.* += 1;
            if (l.text.len == 0 or l.text[0] != '-') return error.Malformed;
            if (std.mem.eql(u8, l.text, "-")) {
                try arr.append(.{ .object = .empty });
                continue;
            }
            if (l.text.len < 3 or l.text[1] != ' ') return error.Malformed;
            const body = l.text[2..];
            if (body[0] == '[') {
                const ih = try self.header(body);
                try arr.append(try self.arrayBody(ih, l.level + 1, at, depth + 1));
            } else if (hasUnquotedColon(body)) {
                var o = std.json.ObjectMap.empty;
                try self.fieldFrom(&o, body, l.level + 1, at, depth + 1);
                while (at.* < self.lines.len and self.lines[at.*].level == l.level + 1) {
                    const f = self.lines[at.*];
                    at.* += 1;
                    try self.fieldFrom(&o, f.text, l.level + 1, at, depth + 1);
                }
                try arr.append(.{ .object = o });
            } else {
                try arr.append(try self.primitive(body));
            }
        }
        return .{ .array = arr };
    }

    fn splitCells(self: *Decoder, text: []const u8, delim: u8, names: bool) Error![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        var i: usize = 0;
        var start: usize = 0;
        while (i <= text.len) {
            if (i < text.len and text[i] == '"') {
                i = (try shared.quotedEnd(text, i)) + 1;
                continue;
            }
            if (i == text.len or text[i] == delim) {
                try out.append(self.arena, text[start..i]);
                start = i + 1;
            }
            i += 1;
        }
        // header names may be quoted keys
        if (names) for (out.items) |*c| if (c.len > 0 and c.*[0] == '"') {
            c.* = try self.unquote(c.*);
        };
        return out.items;
    }

    fn primitive(self: *Decoder, text: []const u8) Error!Value {
        if (text.len > 0 and text[0] == '"') return .{ .string = try self.unquote(text) };
        if (std.mem.eql(u8, text, "null")) return .null;
        if (std.mem.eql(u8, text, "true")) return .{ .bool = true };
        if (std.mem.eql(u8, text, "false")) return .{ .bool = false };
        if (shared.isNumberLike(text)) {
            if (std.mem.indexOfAny(u8, text, ".eE") == null) {
                if (std.fmt.parseInt(i64, text, 10)) |i| return .{ .integer = i } else |_| {}
            }
            return .{ .float = std.fmt.parseFloat(f64, text) catch return error.Malformed };
        }
        return .{ .string = text };
    }

    fn unquote(self: *Decoder, text: []const u8) Error![]const u8 {
        if (text.len < 2 or text[0] != '"' or text[text.len - 1] != '"') return error.Malformed;
        var out: std.ArrayList(u8) = .empty;
        var i: usize = 1;
        while (i < text.len - 1) : (i += 1) {
            if (text[i] != '\\') {
                try out.append(self.arena, text[i]);
                continue;
            }
            i += 1;
            if (i >= text.len - 1) return error.Malformed;
            try out.append(self.arena, switch (text[i]) {
                '\\' => '\\',
                '"' => '"',
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                else => return error.Malformed,
            });
        }
        return out.items;
    }
};

/// Index of the `}` closing the `{` at `start`, skipping quoted names.
fn braceEnd(text: []const u8, start: usize) ?usize {
    var i = start + 1;
    while (i < text.len) : (i += 1) {
        if (text[i] == '"') {
            i = shared.quotedEnd(text, i) catch return null;
            continue;
        }
        if (text[i] == '}') return i;
    }
    return null;
}

fn hasUnquotedColon(text: []const u8) bool {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '"') {
            i = shared.quotedEnd(text, i) catch return false;
            continue;
        }
        if (text[i] == ':') return true;
    }
    return false;
}

/// Equality that treats 3 and 3.0 as the same number, as the format does.
pub fn jsonEql(a: Value, b: Value) bool {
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
            for (x.items, b.array.items) |p, q| if (!jsonEql(p, q)) return false;
            return true;
        },
        .object => |x| {
            if (b != .object or b.object.count() != x.count()) return false;
            var it = x.iterator();
            while (it.next()) |kv| {
                const o = b.object.get(kv.key_ptr.*) orelse return false;
                if (!jsonEql(kv.value_ptr.*, o)) return false;
            }
            return true;
        },
    }
}

fn num(v: Value) ?f64 {
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        .number_string => |s| std.fmt.parseFloat(f64, s) catch null,
        else => null,
    };
}
