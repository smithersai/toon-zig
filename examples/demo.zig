const std = @import("std");
const toon = @import("toon");

pub fn main(init: std.process.Init) !void {
    const Task = struct { name: []const u8, done: bool };
    const tasks = [_]Task{
        .{ .name = "build", .done = true },
        .{ .name = "#review", .done = false },
    };
    const text = try toon.encodeAlloc(init.gpa, tasks, .{ .npm_v2 = true });
    defer init.gpa.free(text);
    std.debug.print("{s}\n", .{text});
}
