//! Generate a temporary pathname without creating a file.
const std = @import("std");

pub fn generate(allocator: std.mem.Allocator) ![]u8 {
    const windows = @import("builtin").os.tag == .windows;
    const names: [3][*:0]const u8 = if (windows) .{ "TMP", "TEMP", "USERPROFILE" } else .{ "TMPDIR", "TEMP", "TMP" };
    const directory = for (names) |name| {
        if (std.c.getenv(name)) |path| {
            if (path[0] != 0) break std.mem.span(path);
        }
    } else if (windows) "." else "/tmp";
    var random: [16]u8 = undefined;
    try std.Io.Threaded.global_single_threaded.io().randomSecure(&random);
    var filename: ["lualike_".len + 2 * random.len]u8 = undefined;
    const name = try std.fmt.bufPrint(&filename, "lualike_{s}", .{std.fmt.bytesToHex(random, .lower)});
    return std.fs.path.join(allocator, &.{ directory, name });
}
