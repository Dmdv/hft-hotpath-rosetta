const std = @import("std");

pub fn build(b: *std.Build) void {
    const root = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = b.standardTargetOptions(.{}),
        .optimize = b.standardOptimizeOption(.{}),
    });
    // LLVM in every mode, so that tests and release code share one backend.
    const exe = b.addExecutable(.{
        .name = "hft_rosetta_zig",
        .root_module = root,
        .use_llvm = true,
    });
    b.installArtifact(exe);

    const tests = b.addTest(.{ .root_module = root, .use_llvm = true });
    b.step("test", "Run the self-checks with runtime safety on").dependOn(&b.addRunArtifact(tests).step);
}
