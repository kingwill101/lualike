//! Library entry point; generate Dart bindings from api.zig only.
comptime {
    _ = @import("lualike_rt.zig");
    _ = @import("api.zig");
}
