const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.addModule("toon", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const unit = b.addTest(.{ .root_module = mod });

    // The conformance suite: toon-format/spec's fixtures, run through the public API.
    const conf = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("test/conformance.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "toon", .module = mod }},
    }) });

    const test_step = b.step("test", "Unit tests and the spec conformance fixtures");
    test_step.dependOn(&b.addRunArtifact(unit).step);
    test_step.dependOn(&b.addRunArtifact(conf).step);
}
