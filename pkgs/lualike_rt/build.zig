const std = @import("std");

fn linkHostLibraries(module: *std.Build.Module) void {
    module.linkSystemLibrary("libcrypto", .{});
    module.linkSystemLibrary("icu-uc", .{});
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const llvm = b.option(bool, "llvm", "Use LLVM and LLD (for hosts with newer libc relocations)");
    // Mach-O linking is handled by Zig, not LLD.
    const lld: ?bool = if (target.result.os.tag.isDarwin()) false else llvm;

    // Library
    const mod = b.createModule(.{
        .root_source_file = b.path("src/lualike_rt.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

    const host_source: std.Build.Module.CSourceFile = .{ .file = b.path("src/bytecode/stdlib/host.c") };
    mod.addCSourceFile(host_source);
    const lib = b.addLibrary(.{
        .name = "lualike_rt",
        .root_module = mod,
        .use_llvm = llvm,
        .use_lld = lld,
    });
    b.installArtifact(lib);

    // Dart code asset. Bindings are generated from api.zig, not runtime internals.
    const native_mod = b.createModule(.{
        .root_source_file = b.path("src/native.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    native_mod.addCSourceFile(host_source);
    linkHostLibraries(native_mod);
    const native = b.addLibrary(.{
        .name = "lualike_rt_native",
        .linkage = .dynamic,
        .root_module = native_mod,
        .use_llvm = llvm,
        .use_lld = lld,
    });
    b.installArtifact(native);

    // Runtime unit tests, executed by `zig build test`.
    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/lualike_rt.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    test_mod.addCSourceFile(host_source);
    linkHostLibraries(test_mod);
    const test_exe = b.addTest(.{
        .name = "lualike_rt-tests",
        .root_module = test_mod,
        .use_llvm = llvm,
        .use_lld = lld,
    });
    const test_run = b.addRunArtifact(test_exe);
    const test_step = b.step("test", "Run Zig runtime tests");
    test_step.dependOn(&test_run.step);

    const runner_mod = b.createModule(.{
        .root_source_file = b.path("src/test_runner.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    runner_mod.linkLibrary(lib);
    linkHostLibraries(runner_mod);
    // The Dart hook passes an explicit target triple even for a native build.
    // Zig then omits the default system paths, and pkg-config normally elides
    // those paths from its -I/-L flags. Query the target packages directly.
    const pkg_config = b.graph.environ_map.get("PKG_CONFIG") orelse "pkg-config";
    for ([_][]const u8{ "libcrypto", "icu-uc" }) |package| {
        const include_dir = std.mem.trimEnd(u8, b.run(&.{ pkg_config, "--variable=includedir", package }), "\r\n");
        const lib_dir = std.mem.trimEnd(u8, b.run(&.{ pkg_config, "--variable=libdir", package }), "\r\n");
        for ([_]*std.Build.Module{ mod, native_mod, test_mod }) |module|
            module.addAfterIncludePath(.{ .cwd_relative = include_dir });
        for ([_]*std.Build.Module{ runner_mod, native_mod, test_mod }) |module|
            module.addLibraryPath(.{ .cwd_relative = lib_dir });
    }
    const runner = b.addTest(.{
        .name = "lualike_rt-abi-tests",
        .root_module = runner_mod,
        .use_llvm = llvm,
        .use_lld = lld,
    });
    const runner_run = b.addRunArtifact(runner);
    const runner_step = b.step("test-runner", "Run exported C ABI regression tests");
    runner_step.dependOn(&runner_run.step);
    test_step.dependOn(&runner_run.step);
}
