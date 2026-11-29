const std = @import("std");
const zon = @import("build.zig.zon");

/// Files from `web/` embedded in the binary, imported by name in `src/web.zig`.
const web_files = [_][]const u8{
    "index.html",
    "station.html",
    "station.js",
    "styles.css",
    "vendor/htmx-2.0.11.min.js",
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Strip debug info (default: on for release builds)") orelse (optimize != .debug);
    // Release scripts pass -Dversion=<tag> so the binary reports the tag.
    const version = b.option([]const u8, "version", "Version reported by --version") orelse zon.version;

    const options = b.addOptions();
    options.addOption([]const u8, "version", version);

    const lib = b.createModule(.{
        .root_source_file = b.path("src/lib.zig"),
        .target = target,
        .optimize = optimize,
    });
    lib.addOptions("build_options", options);
    for (web_files) |name| {
        lib.addAnonymousImport(name, .{ .root_source_file = b.path(b.fmt("web/{s}", .{name})) });
    }

    const exe = b.addExecutable(.{
        .name = "eclipse-web-station",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .strip = strip,
            .imports = &.{.{ .name = "eclipse_web_station", .module = lib }},
        }),
    });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.step.dependOn(b.getInstallStep());
    run.addPassthruArgs();
    b.step("run", "Build and start the app").dependOn(&run.step);

    const simulator = b.addExecutable(.{
        .name = "simulator",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/simulator.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const simulator_run = b.addRunArtifact(simulator);
    simulator_run.addPassthruArgs();
    b.step("simulator", "Run the fake Robot Controller").dependOn(&simulator_run.step);

    const filters = b.option([]const []const u8, "test-filter", "Only run tests whose name contains this text") orelse &.{};
    const tests = b.addTest(.{ .root_module = lib, .filters = filters });
    const run_tests = b.addRunArtifact(tests);
    b.step("test", "Run unit tests").dependOn(&run_tests.step);
}
