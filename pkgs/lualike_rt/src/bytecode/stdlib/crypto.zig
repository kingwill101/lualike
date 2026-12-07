//! Bytecode crypto-library bindings.
//!
//! The Lua API is intentionally thin: argument validation and result creation
//! happen here, while AES-CBC and padding rules live in the shared crypto
//! implementation. Temporary buffers are owned by the call and must be freed
//! on both success and error.
const std = @import("std");
const ext = @import("extension.zig");
const Value = ext.Value;
const Context = ext.Context;
const hash = std.crypto.hash;

pub const names = .{ "md5", "sha1", "sha256", "sha512", "hmac", "aesEncrypt", "aesDecrypt", "randomBytes" };

fn digest(comptime Hash: type, ctx: *Context, data: []const u8, key: ?[]const u8) !Value {
    var out: [Hash.digest_length]u8 = undefined;
    if (key) |k| std.crypto.auth.hmac.Hmac(Hash).create(&out, data, k) else Hash.hash(data, &out, .{});
    return .{ .string = try ctx.allocator.dupe(u8, &std.fmt.bytesToHex(out, .lower)) };
}
pub fn md5(ctx: *Context, args: []const Value) !Value {
    return digest(hash.Md5, ctx, try ext.bytes(ctx, args, 0), null);
}
pub fn sha1(ctx: *Context, args: []const Value) !Value {
    return digest(hash.Sha1, ctx, try ext.bytes(ctx, args, 0), null);
}
pub fn sha256(ctx: *Context, args: []const Value) !Value {
    return digest(hash.sha2.Sha256, ctx, try ext.bytes(ctx, args, 0), null);
}
pub fn sha512(ctx: *Context, args: []const Value) !Value {
    return digest(hash.sha2.Sha512, ctx, try ext.bytes(ctx, args, 0), null);
}
pub fn hmac(ctx: *Context, args: []const Value) !Value {
    const name = try ext.text(args, 0);
    const key = try ext.bytes(ctx, args, 1);
    const data = try ext.bytes(ctx, args, 2);
    inline for (.{ "md5", "sha1", "sha256", "sha512", "sha-1", "sha-256", "sha-512" }, .{ hash.Md5, hash.Sha1, hash.sha2.Sha256, hash.sha2.Sha512, hash.Sha1, hash.sha2.Sha256, hash.sha2.Sha512 }) |n, H|
        if (std.ascii.eqlIgnoreCase(name, n)) return digest(H, ctx, data, key);
    return error.UnknownDigest;
}
pub fn randomBytes(ctx: *Context, args: []const Value) !Value {
    const count = try ext.int(try ext.arg(args, 0));
    if (count < 1 or count > 1024) return error.InvalidRandomByteCount;
    var buf: [1024]u8 = undefined;
    const output = buf[0..@intCast(count)];
    try std.Io.Threaded.global_single_threaded.io().randomSecure(output);
    return ext.byteTable(ctx, output);
}
fn aes(comptime encrypt: bool, ctx: *Context, args: []const Value) !Value {
    const key = try ext.bytes(ctx, args, 0);
    const iv = try ext.bytes(ctx, args, 1);
    const data = try ext.bytes(ctx, args, 2);
    if (key.len != 16 and key.len != 24 and key.len != 32) return error.InvalidKeySize;
    if (iv.len != 16 or data.len > ext.limit) return error.InvalidCipherInput;
    const output = try ctx.allocator.alloc(u8, data.len + 16);
    defer ctx.allocator.free(output);
    const result = try @import("../../shared/aes_cbc.zig").transform(encrypt, key, iv[0..16], data, output);
    return ext.byteTable(ctx, result);
}
pub fn aesEncrypt(ctx: *Context, args: []const Value) !Value {
    return aes(true, ctx, args);
}
pub fn aesDecrypt(ctx: *Context, args: []const Value) !Value {
    return aes(false, ctx, args);
}
