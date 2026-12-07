//! Native stream operations using the target libc's types and constants.
const std = @import("std");
const builtin = @import("builtin");
const c = @cImport({
    @cInclude("stdio.h");
    @cInclude("errno.h");
});

pub fn standardStream(fd: c_int) ?*anyopaque {
    return switch (fd) {
        0 => @ptrCast(c.stdin),
        1 => @ptrCast(c.stdout),
        2 => @ptrCast(c.stderr),
        else => null,
    };
}

pub fn lastError() c_int {
    return std.c._errno().*;
}

pub fn setBuffer(stream: *anyopaque, mode: c_int, size: usize, default_size: c_int) c_int {
    const modes = [_]c_int{ c._IONBF, c._IOFBF, c._IOLBF };
    return c.setvbuf(@ptrCast(@alignCast(stream)), null, modes[@intCast(mode)], if (default_size != 0) c.BUFSIZ else size);
}

pub fn seek(stream: *anyopaque, origin: c_int, offset: i64, position: *i64) c_int {
    const file: *c.FILE = @ptrCast(@alignCast(stream));
    const origins = [_]c_int{ c.SEEK_SET, c.SEEK_CUR, c.SEEK_END };
    const whence = origins[@intCast(origin)];
    if (builtin.os.tag == .windows) {
        if (c._fseeki64(file, offset, whence) != 0) return lastError();
        position.* = c._ftelli64(file);
    } else {
        const off = std.math.cast(c.off_t, offset) orelse return c.EOVERFLOW;
        if (c.fseeko(file, off, whence) != 0) return lastError();
        position.* = c.ftello(file);
    }
    return if (position.* < 0) lastError() else 0;
}
