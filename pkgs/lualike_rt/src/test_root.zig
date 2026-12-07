//! Test-only root: import the production runtime and test helpers without
//! making test support part of the library entry point.
comptime {
    _ = @import("lualike_rt.zig");
    _ = @import("testing/allocator.zig");
    _ = @import("bytecode/stdlib/portable_format.zig");
}
