const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Збережені сторінки сайту й плеєрів: тести читають їх без мережі.
    const fixtures = b.createModule(.{
        .root_source_file = b.path("tests/fixtures/fixtures.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Версія для `-V` (узгоджена з build.zig.zon).
    const build_info = b.addOptions();
    build_info.addOption([]const u8, "version", "0.1.0");

    const exe = b.addExecutable(.{
        .name = "anitube-tui",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    // У релізних збірках символи й таблиці розгортання стека не потрібні:
    // без них бінарник у рази менший, а поведінка не змінюється.
    if (optimize != .debug) {
        exe.root_module.strip = true;
        exe.root_module.unwind_tables = .none;
        exe.root_module.omit_frame_pointer = true;
    }
    exe.root_module.addOptions("build_info", build_info);
    exe.root_module.addImport("fixtures", fixtures);
    exe.root_module.link_libc = true;
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Запустити програму").dependOn(&run_cmd.step);

    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/all_tests.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    tests.root_module.addImport("fixtures", fixtures);
    tests.root_module.link_libc = true;
    const run_tests = b.addRunArtifact(tests);
    b.step("test", "Запустити тести").dependOn(&run_tests.step);
}
