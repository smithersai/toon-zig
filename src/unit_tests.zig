//! Behaviour the spec's JSON fixtures cannot express (host values, raw bytes) plus a round-trip
//! fuzz over generated values.
const std = @import("std");
const toon = @import("root.zig");
const testing = std.testing;

fn enc(v: anytype, opts: toon.EncodeOptions) ![]u8 {
    return toon.encodeAlloc(testing.allocator, v, opts);
}

test "reflection: structs, enums, optionals, unions, slices, arrays" {
    const Kind = enum { warrior, mage };
    const Item = struct { code: []const u8, qty: u32 };
    const Shape = union(enum) { circle: f64, name: []const u8 };
    const Doc = struct {
        id: u64,
        kind: Kind,
        nick: ?[]const u8,
        gone: ?u8 = null,
        items: []const Item,
        tags: [2][]const u8,
        shape: Shape,
        ok: bool,
        nothing: []const u8 = &.{},
        none: []const Item = &.{},
    };
    const doc = Doc{
        .id = 7,
        .kind = .mage,
        .nick = "Ada",
        .items = &.{ .{ .code = "hp1", .qty = 3 }, .{ .code = "mp1", .qty = 1 } },
        .tags = .{ "a", "b" },
        .shape = .{ .circle = 1.5 },
        .ok = true,
    };
    const got = try enc(doc, .{});
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(
        \\id: 7
        \\kind: mage
        \\nick: Ada
        \\gone: null
        \\items[2]{code,qty}:
        \\  hp1,3
        \\  mp1,1
        \\tags[2]: a,b
        \\shape:
        \\  circle: 1.5
        \\ok: true
        \\nothing: ""
        \\none: []
    , got);
}

test "reflection: a toonValue method overrides the mapping" {
    const Id = struct {
        n: u32,
        pub fn toonValue(self: @This(), arena: std.mem.Allocator) std.mem.Allocator.Error!toon.Value {
            return .{ .string = try std.fmt.allocPrint(arena, "id-{d}", .{self.n}) };
        }
    };
    const got = try enc(.{ .who = Id{ .n = 9 } }, .{});
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("who: id-9", got);
}

test "writer output equals allocator output" {
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try toon.encodeTo(&aw.writer, testing.allocator, .{ .a = 1, .b = .{ 1, 2 } }, .{});
    try testing.expectEqualStrings("a: 1\nb[2]: 1,2", aw.written());
}

test "host numbers: -0, NaN and infinities, exponents, big integers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var obj = std.json.ObjectMap.empty;
    try obj.put(a, "neg0", .{ .float = -0.0 });
    try obj.put(a, "nan", .{ .float = std.math.nan(f64) });
    try obj.put(a, "inf", .{ .float = std.math.inf(f64) });
    try obj.put(a, "ninf", .{ .float = -std.math.inf(f64) });
    try obj.put(a, "million", .{ .float = 1e6 });
    try obj.put(a, "tiny", .{ .float = 1e-7 });
    try obj.put(a, "huge", .{ .float = 1e21 });
    try obj.put(a, "edge", .{ .float = 1e-6 });
    try obj.put(a, "big", .{ .number_string = "123456789012345678901234567890" });
    try obj.put(a, "max", .{ .integer = std.math.maxInt(i64) });
    const got = try toon.encodeValueAlloc(a, .{ .object = obj }, .{});
    try testing.expectEqualStrings(
        \\neg0: 0
        \\nan: null
        \\inf: null
        \\ninf: null
        \\million: 1000000
        \\tiny: 1e-7
        \\huge: 1e+21
        \\edge: 0.000001
        \\big: 1.2345678901234568e+29
        \\max: 9223372036854775807
    , got);
}

test "decoded numbers: exponent forms, leading zeros stay strings, out of range stays a string" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = try toon.decode(a, "a: 1.5000\nb: -1E+03\nc: 0e1\nd: -0\ne: 05\nf: 1e999\ng: .5\nh: 0x10\ni: 1_000", .{});
    const o = v.object;
    try testing.expect(toon.eql(o.get("a").?, .{ .float = 1.5 }));
    try testing.expect(toon.eql(o.get("b").?, .{ .integer = -1000 }));
    try testing.expect(toon.eql(o.get("c").?, .{ .integer = 0 }));
    try testing.expect(toon.eql(o.get("d").?, .{ .integer = 0 }));
    for ([_][]const u8{ "e", "f", "g", "h", "i" }) |k| try testing.expect(o.get(k).? == .string);
}

test "ill-formed UTF-8 is an error on both sides, never U+FFFD" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectError(error.InvalidUtf8, toon.encodeValueAlloc(a, .{ .string = "a\xffb" }, .{}));
    var obj = std.json.ObjectMap.empty;
    try obj.put(a, "k\xc3", .{ .integer = 1 });
    try testing.expectError(error.InvalidUtf8, toon.encodeValueAlloc(a, .{ .object = obj }, .{}));
    try testing.expectError(error.InvalidUtf8, toon.decode(a, "a: \xc3(", .{}));
    try testing.expectError(error.InvalidUtf8, toon.decode(a, "a: \xed\xa0\x80", .{ .strict = false }));
}

test "keys with no special meaning, __proto__ included, are plain entries" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = try toon.decode(a, "__proto__: 1\nconstructor: 2\nprototype: 3", .{});
    try testing.expectEqual(@as(usize, 3), v.object.count());
    try testing.expect(v.object.get("__proto__") != null);
    const back = try toon.encodeValueAlloc(a, v, .{});
    try testing.expectEqualStrings("__proto__: 1\nconstructor: 2\nprototype: 3", back);
}

test "a diagnostic names the line" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var d: toon.Diagnostic = .{};
    try testing.expectError(error.Syntax, toon.decodeDiag(arena.allocator(), "a: 1\nb[2]: x", .{}, &d));
    try testing.expectEqual(@as(usize, 2), d.line);
    try testing.expect(d.message.len > 0);
}

test "nesting beyond max_depth is refused, not recursed into" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var text: std.ArrayList(u8) = .empty;
    for (0..300) |i| {
        try text.appendNTimes(a, ' ', i * 2);
        try text.appendSlice(a, "k:\n");
    }
    try testing.expectError(error.Syntax, toon.decode(a, text.items, .{}));
}

fn genString(r: std.Random, a: std.mem.Allocator) ![]const u8 {
    const pool = [_][]const u8{ "a", "b", "Z", "0", "9", " ", ",", ":", "\"", "\\", "[", "]", "{", "}", "-", "|", "\n", "\t", ".", "#", "_", "é", "日", "🙂", "\r", "\x01" };
    const specials = [_][]const u8{ "true", "false", "null", "42", "-1", "1.5", "007", "- x", "-", "", "[]", "#c", "1e5", " x", "x ", "a,b", "a|b", "a\tb" };
    if (r.uintLessThan(u8, 5) == 0) return specials[r.uintLessThan(usize, specials.len)];
    var s: std.ArrayList(u8) = .empty;
    const n = r.uintLessThan(usize, 6);
    for (0..n) |_| try s.appendSlice(a, pool[r.uintLessThan(usize, pool.len)]);
    return s.items;
}

fn genKey(r: std.Random, a: std.mem.Allocator, i: usize) ![]const u8 {
    if (r.uintLessThan(u8, 6) == 0) return genString(r, a);
    return std.fmt.allocPrint(a, "k{d}", .{i});
}

fn genPrimitive(r: std.Random, a: std.mem.Allocator) !toon.Value {
    return switch (r.uintLessThan(u8, 6)) {
        0 => .null,
        1 => .{ .bool = r.boolean() },
        2 => .{ .integer = r.int(i32) },
        3 => .{ .float = @as(f64, @floatFromInt(r.int(i16))) / 8.0 },
        4 => .{ .float = @as(f64, @floatFromInt(r.int(i32))) * std.math.pow(f64, 10, @floatFromInt(r.intRangeAtMost(i32, -30, 30))) },
        else => .{ .string = try genString(r, a) },
    };
}

fn genUniform(r: std.Random, a: std.mem.Allocator, rows: usize, depth: usize) !std.json.Array {
    // rows sharing one shape, with nested groups: the case the tabular forms exist for
    const cols = 1 + r.uintLessThan(usize, 3);
    var names: std.ArrayList([]const u8) = .empty;
    var nested: std.ArrayList(bool) = .empty;
    for (0..cols) |c| {
        try names.append(a, try std.fmt.allocPrint(a, "c{d}", .{c}));
        try nested.append(a, depth < 2 and r.uintLessThan(u8, 4) == 0);
    }
    var arr = std.json.Array.init(a);
    for (0..rows) |_| {
        var o = std.json.ObjectMap.empty;
        for (names.items, nested.items) |nm, is_nested| {
            if (is_nested) {
                const sub = try genUniform(r, a, 1, depth + 1);
                try o.put(a, nm, sub.items[0]);
            } else try o.put(a, nm, try genPrimitive(r, a));
        }
        try arr.append(.{ .object = o });
    }
    return arr;
}

fn genValue(r: std.Random, a: std.mem.Allocator, depth: usize) !toon.Value {
    const kinds: u8 = if (depth >= 4) 1 else 8;
    switch (r.uintLessThan(u8, kinds)) {
        0 => return genPrimitive(r, a),
        1, 2 => {
            var arr = std.json.Array.init(a);
            for (0..r.uintLessThan(usize, 5)) |_| try arr.append(try genValue(r, a, depth + 1));
            return .{ .array = arr };
        },
        3 => return .{ .array = try genUniform(r, a, 1 + r.uintLessThan(usize, 4), 0) },
        4 => {
            // an object of uniform objects: the keyed tabular form
            const entries = try genUniform(r, a, 2 + r.uintLessThan(usize, 3), 0);
            var o = std.json.ObjectMap.empty;
            for (entries.items, 0..) |e, i| try o.put(a, try std.fmt.allocPrint(a, "e{d}", .{i}), e);
            return .{ .object = o };
        },
        else => {
            var o = std.json.ObjectMap.empty;
            for (0..r.uintLessThan(usize, 4)) |i| try o.put(a, try genKey(r, a, i), try genValue(r, a, depth + 1));
            return .{ .object = o };
        },
    }
}

test "round trip over generated values, every delimiter and indent" {
    var prng = std.Random.DefaultPrng.init(0x7001);
    const r = prng.random();
    for (0..4000) |n| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const v = try genValue(r, a, 0);
        const eo: toon.EncodeOptions = .{
            .delimiter = switch (n % 3) {
                0 => .comma,
                1 => .tab,
                else => .pipe,
            },
            .indent_size = if (n % 7 == 0) 4 else 2,
        };
        const text = try toon.encodeValueAlloc(a, v, eo);
        const back = toon.decode(a, text, .{ .indent_size = eo.indent_size }) catch |e| {
            std.debug.print("decode {s} failed on:\n{s}\n", .{ @errorName(e), text });
            return e;
        };
        if (!toon.eql(v, back)) {
            std.debug.print("round trip differs:\n{s}\n", .{text});
            return error.TestUnexpectedResult;
        }
        // the encoder never emits a trailing newline, blank line or trailing space
        try testing.expect(text.len == 0 or text[text.len - 1] != '\n');
        try testing.expect(std.mem.indexOf(u8, text, "\n\n") == null);
        try testing.expect(std.mem.indexOf(u8, text, " \n") == null);
    }
}

test "the npm encoder keeps nested rows in list form without changing the default" {
    const data =
        \\[{"id":1,"n":{"k":"v"}},{"id":2,"n":{"k":"w"}}]
    ;
    const parsed = try std.json.parseFromSlice(toon.Value, testing.allocator, data, .{});
    defer parsed.deinit();
    const current = try toon.encodeValueAlloc(testing.allocator, parsed.value, .{});
    defer testing.allocator.free(current);
    try testing.expectEqualStrings("[2]{id,n{k}}:\n  1,v\n  2,w", current);

    const legacy = try toon.encodeValueAlloc(testing.allocator, parsed.value, .{ .npm_v2 = true });
    defer testing.allocator.free(legacy);
    try testing.expectEqualStrings("[2]:\n  - id: 1\n    n:\n      k: v\n  - id: 2\n    n:\n      k: w", legacy);
}

test "legacy quoting handles plus signs, leading hashes and Unicode padding" {
    const data = [_][]const u8{ "#tag", "+123", "01", "\u{a0}x", "x\u{2007}", "x\u{feff}" };
    const legacy = try enc(data, .{ .npm_v2 = true });
    defer testing.allocator.free(legacy);
    try testing.expectEqualStrings("[6]: #tag,+123,\"01\",\"\u{a0}x\",\"x\u{2007}\",\"x\u{feff}\"", legacy);
    const normal = try enc(data, .{});
    defer testing.allocator.free(normal);
    try testing.expect(std.mem.startsWith(u8, normal, "[6]: \"#tag\",\"+123\","));
}

test "legacy encoding preserves object keys without folding records into a table" {
    const data = .{ .left = .{ .x = 1 }, .right = .{ .x = 2 } };
    const text = try enc(data, .{ .npm_v2 = true });
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("left:\n  x: 1\nright:\n  x: 2", text);
}

test "tuples retain field order and scalars in Zig 0.17" {
    const text = try enc(.{ "first", true, @as(i16, 42) }, .{});
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("[3]: first,true,42", text);
}

fn legacyAllocations(allocator: std.mem.Allocator) !void {
    const text = try toon.encodeAlloc(allocator, .{
        .names = [_][]const u8{ "one", "two,\u{a0}", "#three" },
        .details = .{ .done = false },
    }, .{ .npm_v2 = true });
    defer allocator.free(text);
}

test "legacy encoder releases scratch storage after every allocation failure" {
    try testing.checkAllAllocationFailures(testing.allocator, legacyAllocations, .{});
}

test "zero indentation fails before scanning or flattening nested objects" {
    const a = testing.allocator;
    const input = "outer:\n  field: 1";
    var d: toon.Diagnostic = .{ .line = 99 };
    for ([_]bool{ true, false }) |strict| {
        try testing.expectError(error.InvalidIndent, toon.decodeDiag(a, input, .{ .indent_size = 0, .strict = strict }, &d));
        try testing.expectEqual(@as(usize, 0), d.line);
        try testing.expectEqualStrings("indent_size must be positive", d.message);
    }
    try testing.expectError(error.InvalidIndent, toon.decode(a, "", .{ .indent_size = 0 }));
    try testing.expectError(error.InvalidIndent, enc(.{ .outer = .{ .field = 1 } }, .{ .indent_size = 0 }));
    try testing.expectError(error.InvalidIndent, toon.encodeValueAlloc(a, .null, .{ .indent_size = 0, .npm_v2 = true }));
}

test "large literals and typed integers follow the same number formatting rules" {
    const a = testing.allocator;
    const literal = try enc(18446744073709551615, .{});
    defer a.free(literal);
    const typed = try enc(@as(u64, 18446744073709551615), .{});
    defer a.free(typed);
    try testing.expectEqualStrings("18446744073709552000", literal);
    try testing.expectEqualStrings(literal, typed);

    const native = try enc(9007199254740993, .{});
    defer a.free(native);
    const js = try enc(9007199254740993, .{ .npm_v2 = true });
    defer a.free(js);
    try testing.expectEqualStrings("9007199254740993", native);
    try testing.expectEqualStrings("9007199254740992", js);
}

test "equality keeps adjacent integers distinct beyond binary64 precision" {
    const even: toon.Value = .{ .integer = 9007199254740992 };
    const odd: toon.Value = .{ .integer = 9007199254740993 };
    const decimal: toon.Value = .{ .number_string = "9007199254740993" };
    const rounded: toon.Value = .{ .float = 9007199254740992.0 };
    try testing.expect(!toon.eql(even, odd));
    try testing.expect(!toon.eql(odd, rounded));
    try testing.expect(!toon.eql(rounded, decimal));
    try testing.expect(toon.eql(decimal, odd));
    try testing.expect(toon.eql(rounded, even));
    try testing.expect(toon.eql(.{ .number_string = "3e0" }, .{ .integer = 3 }));
    try testing.expect(!toon.eql(.{ .number_string = "bad" }, .{ .integer = 0 }));
    try testing.expect(!toon.eql(.{ .integer = std.math.maxInt(i64) }, .{ .float = 0x1p63 }));
    try testing.expect(toon.eql(.{ .integer = std.math.minInt(i64) }, .{ .float = -0x1p63 }));
}

test "diagnostics identify malformed headers, escapes, and indentation" {
    const Case = struct { source: []const u8, line: usize, reason: []const u8 };
    for ([_]Case{
        .{ .source = "hello\nkey: val", .line = 1, .reason = "top-level document must start with a key-value or array-header line" },
        .{ .source = "a: 1\n  b: 2", .line = 2, .reason = "over-indented line" },
        .{ .source = "ok: 1\nbad[1]{x: 4", .line = 2, .reason = "invalid array header" },
        .{ .source = "x: \"abc\\q\"", .line = 1, .reason = "invalid escape sequence" },
        .{ .source = "a: 1\nb: \"x", .line = 2, .reason = "unterminated string" },
    }) |case| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var diag: toon.Diagnostic = .{};
        try testing.expectError(error.Syntax, toon.decodeDiag(arena.allocator(), case.source, .{}, &diag));
        try testing.expectEqual(case.line, diag.line);
        try testing.expectEqualStrings(case.reason, diag.message);
    }
}

test "relaxed row indentation and colons in the final column" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const input = "rows[1]{n,time}:\n\t\t1,12:45";
    try testing.expectError(error.Syntax, toon.decode(a, input, .{}));
    const decoded = try toon.decode(a, input, .{ .strict = false });
    const row = decoded.object.get("rows").?.array.items[0].object;
    try testing.expectEqualStrings("12:45", row.get("time").?.string);
    try testing.expectError(error.Syntax, toon.decode(a, "rows[1]{n,time}:\n  other: 1,12", .{}));
}

test "preserve a leading byte order mark and non-ASCII text" {
    const text = try enc("\u{feff}value", .{});
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("\"\u{feff}value\"", text);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const decoded = try toon.decode(arena.allocator(), text, .{});
    try testing.expectEqualStrings("\u{feff}value", decoded.string);
    const npm = try enc("雪", .{ .npm_v2 = true });
    defer testing.allocator.free(npm);
    try testing.expectEqualStrings("雪", npm);
}
