//! Native/AOT library entry point. Public session exports remain in api.zig.
comptime {
    _ = @import("source/runtime.zig");
    _ = @import("testing/allocator.zig");
}
