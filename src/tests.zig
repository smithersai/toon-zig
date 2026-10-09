const std = @import("std");
const toon = @import("root.zig");
const testing = std.testing;

/// JSON in, TOON out must equal `want`, and decoding `want` must give the JSON back.
fn check(json: []const u8, want: []const u8, opts: toon.Options) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = try std.json.parseFromSliceLeaky(toon.Value, a, json, .{});
    const got = try toon.encodeValueAlloc(a, v, opts);
    try testing.expectEqualStrings(want, got);
    const back = try toon.decode(a, want, opts);
    try testing.expect(toon.jsonEql(v, back));
}

test "the format overview: nested objects, inline arrays, empty arrays" {
    try check(
        \\{"user":{"id":123,"name":"Ada","tags":["reading","gaming"],"active":true,"preferences":[]}}
    ,
        \\user:
        \\  id: 123
        \\  name: Ada
        \\  tags[2]: reading,gaming
        \\  active: true
        \\  preferences[0]:
        \\
    , .{});
}

test "uniform arrays of flat objects are tabular" {
    try check(
        \\{"items":[{"sku":"A1","qty":2,"price":9.99},{"sku":"B2","qty":1,"price":14.5}]}
    ,
        \\items[2]{sku,qty,price}:
        \\  A1,2,9.99
        \\  B2,1,14.5
        \\
    , .{});
}

test "mixed arrays are lists" {
    try check(
        \\{"items":[1,{"a":1},"text"]}
    ,
        \\items[3]:
        \\  - 1
        \\  - a: 1
        \\  - text
        \\
    , .{});
}

test "objects as list items keep their remaining fields aligned under the first" {
    try check(
        \\{"items":[{"id":1,"name":"First"},{"id":2,"name":"Second","extra":true}]}
    ,
        \\items[2]:
        \\  - id: 1
        \\    name: First
        \\  - id: 2
        \\    name: Second
        \\    extra: true
        \\
    , .{});
}

test "arrays of arrays" {
    try check(
        \\{"pairs":[[1,2],[3,4]]}
    ,
        \\pairs[2]:
        \\  - [2]: 1,2
        \\  - [2]: 3,4
        \\
    , .{});
}

test "an object list item whose first field is a tabular array" {
    try check(
        \\{"items":[{"users":[{"id":1,"name":"Ada"},{"id":2,"name":"Bob"}],"status":"active"}]}
    ,
        \\items[1]:
        \\  - users[2]{id,name}:
        \\      1,Ada
        \\      2,Bob
        \\    status: active
        \\
    , .{});
}

test "empty object item and empty nested object" {
    try check(
        \\{"a":{},"l":[{},{"x":1},[]]}
    ,
        \\a:
        \\l[3]:
        \\  -
        \\  - x: 1
        \\  - [0]:
        \\
    , .{});
}

test "root arrays and root primitives" {
    try check("[\"x\",\"y\",\"z\"]", "[3]: x,y,z\n", .{});
    try check("[{\"a\":1},{\"a\":2}]", "[2]{a}:\n  1\n  2\n", .{});
    try check("\"hello\"", "hello\n", .{});
    try check("42", "42\n", .{});
    try check("null", "null\n", .{});
}

test "strings are quoted exactly when they would be misread" {
    try check(
        \\{"a":"hello, world","b":"true","c":"42","d":"","e":" pad ","f":"line1\nline2","g":"say \"hi\"","h":"- x","i":"a:b","j":"[x]","k":"007","l":"-","m":"3.5e2","n":"ok - fine","o":"back\\slash","p":"null"}
    ,
        \\a: "hello, world"
        \\b: "true"
        \\c: "42"
        \\d: ""
        \\e: " pad "
        \\f: "line1\nline2"
        \\g: "say \"hi\""
        \\h: "- x"
        \\i: "a:b"
        \\j: "[x]"
        \\k: "007"
        \\l: "-"
        \\m: "3.5e2"
        \\n: ok - fine
        \\o: "back\\slash"
        \\p: "null"
        \\
    , .{});
}

test "keys that are not plain identifiers are quoted" {
    try check(
        \\{"plain_key":1,"with space":2,"a.b":3,"":4,"9lives":5}
    ,
        \\plain_key: 1
        \\"with space": 2
        \\"a.b": 3
        \\"": 4
        \\"9lives": 5
        \\
    , .{});
}

test "numbers are canonical decimal, -0 is 0, non-finite is null" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var obj = std.json.ObjectMap.empty;
    try obj.put(a, "big", .{ .float = 1e6 });
    try obj.put(a, "neg0", .{ .float = -0.0 });
    try obj.put(a, "nan", .{ .float = std.math.nan(f64) });
    try obj.put(a, "inf", .{ .float = std.math.inf(f64) });
    try obj.put(a, "frac", .{ .float = 0.1 });
    try obj.put(a, "huge", .{ .float = 1e21 });
    try obj.put(a, "exp", .{ .number_string = "1e3" });
    const got = try toon.encodeValueAlloc(a, .{ .object = obj }, .{});
    try testing.expectEqualStrings("big: 1000000\nneg0: 0\nnan: null\ninf: null\nfrac: 0.1\nhuge: 1000000000000000000000\nexp: 1000\n", got);
}

test "a tab delimiter is announced in the bracket and used in the header and rows" {
    try check(
        \\{"items":[{"sku":"A1","name":"Widget","qty":2},{"sku":"B2","name":"Gadget","qty":1}],"tags":["a","b"]}
    ,
        "items[2\t]{sku\tname\tqty}:\n  A1\tWidget\t2\n  B2\tGadget\t1\ntags[2\t]: a\tb\n",
        .{ .delimiter = .tab },
    );
}

test "a pipe delimiter" {
    try check(
        \\{"tags":["reading","gaming","coding"],"rows":[{"a":"x|y","b":1}]}
    ,
        \\tags[3|]: reading|gaming|coding
        \\rows[1|]{a|b}:
        \\  "x|y"|1
        \\
    , .{ .delimiter = .pipe });
}

test "the length marker" {
    try check(
        \\{"tags":["a","b","c"],"items":[{"sku":"A1","qty":2},{"sku":"B2","qty":1}]}
    ,
        \\tags[#3]: a,b,c
        \\items[#2]{sku,qty}:
        \\  A1,2
        \\  B2,1
        \\
    , .{ .length_marker = true });
}

test "indent is configurable" {
    try check(
        \\{"a":{"b":{"c":1}},"l":[{"x":1,"y":[2]}]}
    ,
        \\a:
        \\    b:
        \\        c: 1
        \\l[1]:
        \\    - x: 1
        \\        y[1]: 2
        \\
    , .{ .indent = 4 });
}

test "max_bytes cuts at a row boundary and says so" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var items = std.json.Array.init(a);
    for (0..1000) |i| {
        var o = std.json.ObjectMap.empty;
        try o.put(a, "n", .{ .integer = @intCast(i) });
        try o.put(a, "name", .{ .string = "some text" });
        try items.append(.{ .object = o });
    }
    var root = std.json.ObjectMap.empty;
    try root.put(a, "rows", .{ .array = items });
    const got = try toon.encodeValueAlloc(a, .{ .object = root }, .{ .max_bytes = 500 });
    try testing.expect(got.len <= 500);
    try testing.expect(std.mem.endsWith(u8, got, "truncated: true\n"));
    const back = try toon.decode(a, got, .{});
    const rows = back.object.get("rows").?.array;
    try testing.expect(rows.items.len > 10 and rows.items.len < 1000);
    try testing.expect(back.object.get("truncated").?.bool);
}

test "arbitrary Zig values encode by reflection" {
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
    const got = try toon.encodeAlloc(testing.allocator, doc, .{});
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
        \\
    , got);
}

test "encode to a writer" {
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try toon.encodeTo(&aw.writer, testing.allocator, .{ .a = 1 }, .{});
    try testing.expectEqualStrings("a: 1\n", aw.written());
}

test "decoder rejects a wrong declared length and bad indentation" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectError(error.Malformed, toon.decode(a, "t[3]: a,b\n", .{}));
    try testing.expectError(error.Malformed, toon.decode(a, "t[2]{a}:\n  1\n", .{}));
    try testing.expectError(error.Malformed, toon.decode(a, "a:\n b: 1\n", .{}));
}

fn genString(r: std.Random, a: std.mem.Allocator) ![]const u8 {
    const alphabet = "abcXYZ019 ,:\"\\[]{}-|\n\t.#_=é";
    const n = r.uintLessThan(usize, 7);
    var s: std.ArrayList(u8) = .empty;
    for (0..n) |_| {
        // é is two bytes; pick whole characters
        const k = r.uintLessThan(usize, alphabet.len - 1);
        if (alphabet[k] == 0xc3) {
            try s.appendSlice(a, "é");
        } else if (alphabet[k] != 0xa9) {
            try s.append(a, alphabet[k]);
        }
    }
    if (r.boolean() and s.items.len > 0 and r.uintLessThan(u8, 4) == 0) {
        const words = [_][]const u8{ "true", "false", "null", "42", "-1", "1.5", "007", "- x", "-" };
        return words[r.uintLessThan(usize, words.len)];
    }
    return s.items;
}

fn genValue(r: std.Random, a: std.mem.Allocator, depth: usize) !toon.Value {
    const kinds: u8 = if (depth >= 4) 5 else 8;
    switch (r.uintLessThan(u8, kinds)) {
        0 => return .null,
        1 => return .{ .bool = r.boolean() },
        2 => return .{ .integer = r.int(i32) },
        3 => return .{ .float = @as(f64, @floatFromInt(r.int(i16))) / 8.0 },
        4 => return .{ .string = try genString(r, a) },
        5 => {
            var arr = std.json.Array.init(a);
            const n = r.uintLessThan(usize, 5);
            for (0..n) |_| try arr.append(try genValue(r, a, depth + 1));
            return .{ .array = arr };
        },
        6 => {
            // a uniform table, the common case
            var arr = std.json.Array.init(a);
            const rows = 1 + r.uintLessThan(usize, 4);
            const cols = 1 + r.uintLessThan(usize, 3);
            for (0..rows) |_| {
                var o = std.json.ObjectMap.empty;
                for (0..cols) |c| {
                    const key = try std.fmt.allocPrint(a, "c{d}", .{c});
                    try o.put(a, key, switch (r.uintLessThan(u8, 3)) {
                        0 => toon.Value{ .integer = r.int(i16) },
                        1 => toon.Value{ .string = try genString(r, a) },
                        else => toon.Value{ .bool = r.boolean() },
                    });
                }
                try arr.append(.{ .object = o });
            }
            return .{ .array = arr };
        },
        else => {
            var o = std.json.ObjectMap.empty;
            const n = r.uintLessThan(usize, 4);
            for (0..n) |i| {
                const key = if (r.uintLessThan(u8, 5) == 0) try genString(r, a) else try std.fmt.allocPrint(a, "k{d}", .{i});
                try o.put(a, key, try genValue(r, a, depth + 1));
            }
            return .{ .object = o };
        },
    }
}

test "round trip over generated values, every delimiter" {
    var prng = std.Random.DefaultPrng.init(0x7001);
    const r = prng.random();
    for (0..3000) |n| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        // the root must be an object or array: a lone string at the root has no structure to carry
        var v = try genValue(r, a, 0);
        if (v != .object and v != .array) {
            var o = std.json.ObjectMap.empty;
            try o.put(a, "v", v);
            v = .{ .object = o };
        }
        const opts: toon.Options = .{
            .delimiter = switch (n % 3) {
                0 => .comma,
                1 => .tab,
                else => .pipe,
            },
            .length_marker = n % 5 == 0,
            .indent = if (n % 7 == 0) 4 else 2,
        };
        const text = try toon.encodeValueAlloc(a, v, opts);
        const back = toon.decode(a, text, opts) catch |e| {
            std.debug.print("decode {s} failed on:\n{s}\n", .{ @errorName(e), text });
            return e;
        };
        if (!toon.jsonEql(v, back)) {
            std.debug.print("round trip differs:\n{s}\n", .{text});
            return error.TestUnexpectedResult;
        }
    }
}
