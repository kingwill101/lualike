//! Standard-library registration for native targets.
//!
//! This module is deliberately separate from `portable_libraries.zig`: native
//! builds may use libc-backed streams, calendar, locale, and filesystem
//! providers, while freestanding targets must not import those modules.
const std = @import("std");
const vm = @import("vm.zig");
const wire = @import("../testing/tripwire.zig").module(enum { install_library }, error{OutOfMemory});

const libraries = .{
    .{ "base", @import("stdlib/base.zig") },
    .{ "convert", @import("stdlib/convert.zig") },
    .{ "crypto", @import("stdlib/crypto.zig") },
    .{ "logging", @import("stdlib/logging.zig") },
    .{ "dart_string", @import("stdlib/dart_string.zig") },
    .{ "math", @import("stdlib/math.zig") },
    .{ "string", @import("stdlib/string.zig") },
    .{ "utf8", @import("stdlib/utf8.zig") },
    .{ "table", @import("stdlib/table.zig") },
    .{ "debug", @import("stdlib/debug.zig") },
    .{ "io", @import("stdlib/io.zig") },
    .{ "os", @import("stdlib/os.zig") },
    .{ "coroutine", @import("stdlib/coroutine.zig") },
    .{ "package", @import("stdlib/package.zig") },
};

/// Installs native standard libraries incrementally, preserving retry behavior
/// when an allocation fails during one library's registration.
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

test "retrying library installation preserves completed modules and their globals" {
    var env: vm.Environment = .{ .allocator = std.testing.allocator };
    defer env.deinit();
    defer wire.reset();
    wire.errorAfter(.install_library, error.OutOfMemory, 2);
    try std.testing.expectError(error.OutOfMemory, open(&env));
    try wire.end(.reset);
    const globals = try env.globalTable();
    const loaded = try env.loadedModules();
    const convert = loaded.get(.{ .string = "convert" }).table;
    try std.testing.expect(globals.get(.{ .string = "crypto" }) == .nil);
    try convert.set(.{ .string = "marker" }, .{ .integer = 7 });
    try open(&env);
    try std.testing.expectEqual(convert, globals.get(.{ .string = "convert" }).table);
    try std.testing.expectEqual(7, convert.get(.{ .string = "marker" }).integer);
    try std.testing.expect(globals.get(.{ .string = "crypto" }) == .table);
    try std.testing.expect(globals.get(.{ .string = "package" }).table.get(.{ .string = "searchers" }) == .table);
    const tables = env.tables.items.len;
    try open(&env);
    try std.testing.expectEqual(tables, env.tables.items.len);
}
