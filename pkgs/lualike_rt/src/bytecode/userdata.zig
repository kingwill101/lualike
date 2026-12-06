//! Environment-owned userdata payloads. File handles are borrowed from the host.
const std = @import("std");

pub fn FileUserdata(comptime Table: type) type {
    return struct {
        file: std.Io.File,
        metatable: ?*Table = null,
    };
}
