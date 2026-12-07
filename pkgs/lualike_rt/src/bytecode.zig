//! Zig embedding interface for the Lua 5.5 register VM.
pub const vm = @import("bytecode/vm.zig");
pub const compiler = @import("bytecode/compiler.zig");
pub const HostServices = @import("bytecode/host_services.zig").HostServices;
pub const Service = @import("bytecode/host_services.zig").Service;
