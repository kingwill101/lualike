//! Generate a temporary pathname without creating a file.
const std = @import("std");

const win = std.os.windows;
extern "rpcrt4" fn UuidCreate(*win.GUID) callconv(.winapi) i32;

pub fn generate(allocator: std.mem.Allocator) ![]u8 {
    const windows = @import("builtin").os.tag == .windows;
    const names: [3][]const u8 = if (windows) .{ "TMP", "TEMP", "USERPROFILE" } else .{ "TMPDIR", "TEMP", "TMP" };
    const configured = for (names) |name| {
        if (try @import("process_environment.zig").get(allocator, name)) |path| {
            if (path.len > 0) break path;
            allocator.free(path);
        }
    } else null;
    defer if (configured) |path| allocator.free(path);
    const directory = configured orelse if (windows) "." else "/tmp";
    var random: [16]u8 = undefined;
    if (windows) {
        var guid: win.GUID = undefined;
        // A UUID guaranteed unique on this machine is sufficient for a local path.
        switch (UuidCreate(&guid)) {
            0, 1824 => random = std.mem.asBytes(&guid).*,
            else => return error.TempNameUnavailable,
        }
    } else try std.Io.Threaded.global_single_threaded.io().randomSecure(&random);
    var filename: ["lualike_".len + 2 * random.len]u8 = undefined;
    const name = try std.fmt.bufPrint(&filename, "lualike_{s}", .{std.fmt.bytesToHex(random, .lower)});
    return std.fs.path.join(allocator, &.{ directory, name });
}

test "generated temporary pathnames contain a distinct 128-bit identifier" {
    const allocator = std.testing.allocator;
    const first = try generate(allocator);
    defer allocator.free(first);
    const second = try generate(allocator);
    defer allocator.free(second);
    try std.testing.expect(!std.mem.eql(u8, first, second));
    const basename = std.fs.path.basename(first);
    try std.testing.expect(std.mem.startsWith(u8, basename, "lualike_"));
    const identifier = basename["lualike_".len..];
    try std.testing.expectEqual(32, identifier.len);
    for (identifier) |digit| try std.testing.expect(std.ascii.isHex(digit));
}
