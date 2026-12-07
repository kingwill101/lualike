//! Standard-library registration for the freestanding portable VM.
//!
//! Platform libraries are intentionally absent here. Browser and other
//! restricted hosts install their capabilities through `HostServices`; this
//! entrypoint keeps libc-backed IO, process, locale, and native filesystem
//! modules out of the Wasm dependency graph.
const vm = @import("vm.zig");
const wire = @import("../testing/tripwire.zig").module(enum { install_library }, error{OutOfMemory});

const libraries = .{
    .{ "base", @import("stdlib/base.zig") },
    .{ "convert", @import("stdlib/convert.zig") },
    .{ "logging", @import("stdlib/logging.zig") },
    .{ "dart_string", @import("stdlib/dart_string.zig") },
    .{ "math", @import("stdlib/math.zig") },
    .{ "os", @import("stdlib/portable_os.zig") },
    .{ "io", @import("stdlib/portable_io.zig") },
    .{ "string", @import("stdlib/string.zig") },
    .{ "utf8", @import("stdlib/utf8.zig") },
    .{ "table", @import("stdlib/table.zig") },
    .{ "coroutine", @import("stdlib/coroutine.zig") },
    .{ "package", @import("stdlib/package.zig") },
};

/// Installs libraries whose behavior is independent of native filesystem and
/// process providers.
pub fn open(env: *vm.Environment) !void {
    if (env.installed_library_count == libraries.len) return;
    _ = try env.ownValue(.{ .string = "StringMemoryLimit" });
    _ = try env.ownValue(.{ .string = "OutOfMemory" });
    inline for (libraries, 0..) |entry, index| {
        if (env.installed_library_count == index) {
            const library = entry[1];
            try wire.check(.install_library);
            if (comptime @hasDecl(library, "Library")) {
                try library.Library(vm).install(env);
            } else if (comptime @hasDecl(library, "install")) {
                try library.install(env);
            } else {
                try env.registerModule(
                    entry[0],
                    try @import("stdlib/extension.zig").module(
                        env,
                        library,
                        library.names,
                    ),
                );
            }
            env.installed_library_count += 1;
        }
    }
}
