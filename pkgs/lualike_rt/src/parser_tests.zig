//! Frontend tests independent of either execution engine.
test {
    _ = @import("frontend/parser.zig");
    _ = @import("frontend/readonly.zig");
}
