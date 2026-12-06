//! Standalone bytecode tests; src/ is the module root for shared imports.
test {
    _ = @import("bytecode/vm.zig");
    _ = @import("bytecode/stdlib/io.zig");
    _ = @import("bytecode/stdlib/os.zig");
}
