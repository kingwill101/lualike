//! Userdata wrappers owned by the bytecode environment.
//!
//! Userdata carries host resources, currently including file-backed values.
//! The VM treats the payload as opaque while the standard libraries perform
//! type checks and resource operations. Finalization must release the host
//! resource exactly once, including when allocation or session shutdown is
//! interrupted by an error.
pub fn FileUserdata(comptime Table: type) type {
    return struct {
        /// Optional host file identity. The portable VM stores only an opaque
        /// numeric handle; native providers may map it to `std.Io.File` or a
        /// CRT stream, while browser providers use their own session table.
        file: ?u64,
        host_id: ?i64 = null,
        /// Root the unpublished handle until open or its rollback completes.
        open_pending: bool = false,
        retired_next: ?*@This() = null,
        /// Owned C `FILE*` for files opened by the io library. Process streams
        /// leave this null until first use and are never closed by scripts.
        stream: ?*anyopaque = null,
        closer: ?*const fn (*anyopaque) callconv(.c) c_int = null,
        pipe: bool = false,
        closed: bool = false,
        metatable: ?*Table = null,
        pub fn close(self: *@This()) c_int {
            const release = self.closer orelse return 0;
            const status = release(self.stream.?);
            self.closer = null;
            self.stream = null;
            self.closed = true;
            return status;
        }
    };
}
