//! Runs toon-format/spec's language-agnostic fixtures (vendored under fixtures/, see SOURCE)
//! through the public API. A fixture is keyed by file and index; names are prose.
const std = @import("std");
const toon = @import("toon");
const testing = std.testing;

const encode_files = [_][]const u8{
    "arrays-nested", "arrays-objects", "arrays-primitive", "arrays-tabular", "delimiters",
    "objects-keyed", "objects",        "primitives",       "whitespace",
};
const decode_files = [_][]const u8{
    "arrays-nested", "arrays-primitive",   "arrays-tabular",    "blank-lines",   "comments",
    "delimiters",    "indentation-errors", "numbers",           "objects-keyed", "objects",
    "primitives",    "root-form",          "validation-errors", "whitespace",
};

fn encodeFixture(comptime name: []const u8) []const u8 {
    return @embedFile("fixtures/encode/" ++ name ++ ".json");
}
fn decodeFixture(comptime name: []const u8) []const u8 {
    return @embedFile("fixtures/decode/" ++ name ++ ".json");
}

const spec_major = 4;
const spec_minor = 4;

fn newerThanSpec(v: []const u8) bool {
    var it = std.mem.splitScalar(u8, v, '.');
    const major = std.fmt.parseInt(u32, it.next() orelse return false, 10) catch return false;
    const minor = std.fmt.parseInt(u32, it.next() orelse "0", 10) catch return false;
    return major > spec_major or (major == spec_major and minor > spec_minor);
}

const Tally = struct { run: usize = 0, failed: usize = 0, skipped: usize = 0 };

fn runFile(comptime kind: []const u8, name: []const u8, text: []const u8, tally: *Tally) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const doc = try std.json.parseFromSliceLeaky(std.json.Value, a, text, .{});
    const tests = doc.object.get("tests").?.array.items;
    for (tests, 0..) |t, idx| {
        const o = t.object;
        if (o.get("minSpecVersion")) |v| if (newerThanSpec(v.string)) {
            tally.skipped += 1;
            continue;
        };
        tally.run += 1;
        const should_error = if (o.get("shouldError")) |b| b.bool else false;
        var enc_opts: toon.EncodeOptions = .{};
        var dec_opts: toon.DecodeOptions = .{};
        if (o.get("options")) |opts| {
            if (opts.object.get("delimiter")) |d| {
                enc_opts.delimiter = switch (d.string[0]) {
                    ',' => .comma,
                    '\t' => .tab,
                    '|' => .pipe,
                    else => unreachable,
                };
            }
            if (opts.object.get("indentSize")) |n| {
                enc_opts.indent_size = @intCast(n.integer);
                dec_opts.indent_size = @intCast(n.integer);
            }
            if (opts.object.get("strict")) |s| dec_opts.strict = s.bool;
        }
        const input = o.get("input").?;
        const expected = o.get("expected").?;
        var ok = true;
        var why: []const u8 = "";
        if (comptime std.mem.eql(u8, kind, "encode")) {
            if (toon.encodeValueAlloc(a, input, enc_opts)) |got| {
                if (should_error) {
                    ok = false;
                    why = "expected an error";
                } else if (!std.mem.eql(u8, got, expected.string)) {
                    ok = false;
                    why = try std.fmt.allocPrint(a, "got:\n{s}\nwant:\n{s}", .{ got, expected.string });
                }
            } else |_| {
                ok = should_error;
                why = "unexpected error";
            }
        } else {
            var diag: toon.Diagnostic = .{};
            if (toon.decodeDiag(a, input.string, dec_opts, &diag)) |got| {
                if (should_error) {
                    ok = false;
                    why = "expected an error";
                } else if (!toon.eql(got, expected)) {
                    ok = false;
                    var aw: std.Io.Writer.Allocating = .init(a);
                    try std.json.Stringify.value(got, .{}, &aw.writer);
                    why = try std.fmt.allocPrint(a, "got {s}", .{aw.written()});
                }
            } else |_| {
                ok = should_error;
                why = try std.fmt.allocPrint(a, "unexpected error at line {d}: {s}", .{ diag.line, diag.message });
            }
        }
        if (!ok) {
            tally.failed += 1;
            std.debug.print("FAIL {s}/{s}[{d}] {s}\n  {s}\n", .{ kind, name, idx, o.get("name").?.string, why });
        }
    }
}

test "encode fixtures" {
    var tally: Tally = .{};
    inline for (encode_files) |f| try runFile("encode", f, encodeFixture(f), &tally);
    try testing.expectEqual(@as(usize, 0), tally.failed);
    try testing.expect(tally.run >= 160);
}

test "decode fixtures" {
    var tally: Tally = .{};
    inline for (decode_files) |f| try runFile("decode", f, decodeFixture(f), &tally);
    try testing.expectEqual(@as(usize, 0), tally.failed);
    try testing.expect(tally.run >= 404);
}
