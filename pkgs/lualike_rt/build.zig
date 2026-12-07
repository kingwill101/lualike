const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const llvm = b.option(bool, "llvm", "Use LLVM and LLD (for hosts with newer libc relocations)");
    // Mach-O linking is handled by Zig, not LLD.
    const lld: ?bool = if (target.result.os.tag.isDarwin()) false else llvm;

    const bytecode = b.addModule("lualike_bytecode", .{
        .root_source_file = b.path("src/bytecode.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const embed_test = b.addTest(.{
        .name = "zig-embedding",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/zig_embedding_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "lualike_bytecode", .module = bytecode }},
        }),
        .use_llvm = llvm,
        .use_lld = lld,
    });
    const embed_run = b.addRunArtifact(embed_test);
    b.step("test-embedding", "Test embedding the VM directly from Zig").dependOn(&embed_run.step);

    // Library
    const mod = b.createModule(.{
        .root_source_file = b.path("src/lualike_rt.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });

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
        .root_source_file = b.path("src/test_root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const test_exe = b.addTest(.{
        .name = "lualike_rt-tests",
        .root_module = test_mod,
        .use_llvm = llvm,
        .use_lld = lld,
    });
    const test_run = b.addRunArtifact(test_exe);
    const test_step = b.step("test", "Run Zig runtime tests");
    test_step.dependOn(&test_run.step);
    test_step.dependOn(&embed_run.step);

    const runner_mod = b.createModule(.{
        .root_source_file = b.path("src/test_runner.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    runner_mod.addIncludePath(b.path("include"));
    runner_mod.linkLibrary(lib);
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

    // Portable bytecode VM asset. This root intentionally excludes the source
    // engine and native libc/platform providers; browser hosts install files,
    // streams, and callbacks through HostServices.
    const wasm_target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .freestanding,
    });
    const wasm_module = b.createModule(.{
        .root_source_file = b.path("src/wasm.zig"),
        .target = wasm_target,
        .optimize = optimize,
        .single_threaded = true,
    });
    const wasm = b.addExecutable(.{
        .name = "lualike_rt_wasm",
        .root_module = wasm_module,
        .use_llvm = llvm,
        .use_lld = lld,
    });
    wasm.entry = .disabled;
    wasm.rdynamic = true;
    wasm.export_memory = true;
    const wasm_step = b.step("wasm", "Build the portable bytecode Wasm asset");
    wasm_step.dependOn(&b.addInstallArtifact(wasm, .{}).step);

    // Diagnostic source-to-bytecode round-trip CLI. This intentionally stays
    // separate from NativeLuaSession, whose source entrypoint is a tree-walk
    // interpreter.
    const source_bytecode_module = b.createModule(.{
        .root_source_file = b.path("src/source_bytecode_cli.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const source_bytecode = b.addExecutable(.{
        .name = "lualike_rt_source_bytecode",
        .root_module = source_bytecode_module,
        .use_llvm = llvm,
        .use_lld = lld,
    });
    b.installArtifact(source_bytecode);
}
