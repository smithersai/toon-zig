//! Encode one JSON value per line of output. JSON string framing preserves
//! newlines and control characters inside the rendered TOON.
const std = @import("std");
const toon = @import("toon");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 2 or !std.Io.Dir.path.isAbsolute(args[1])) return error.ExpectedInputPath;
    const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .limited(32 << 20));
    const values = try std.json.parseFromSliceLeaky([]const toon.Value, arena, bytes, .{});
    var buf: [8192]u8 = undefined;
    var output = std.Io.File.stdout().writer(init.io, &buf);
    const w = &output.interface;
    for (values) |v| {
        const actual = try toon.encodeValueAlloc(init.gpa, v, .{ .npm_v2 = true });
        defer init.gpa.free(actual);
        try std.json.Stringify.value(actual, .{}, w);
        try w.writeByte('\n');
    }
    try w.flush();
}
