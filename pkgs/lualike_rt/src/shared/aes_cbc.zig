//! AES-CBC with PKCS#7 padding for the Lua crypto library.
const std = @import("std");
const aes = std.crypto.core.aes;
const Block = aes.Block;

// The standard library supplies AES round operations and 128/256-bit key
// schedules. AES-192 expands six key words into thirteen round keys.
const Aes192 = struct {
    keys: [13]Block,

    fn initEnc(key: [24]u8) Aes192 {
        var expanded: [208]u8 = undefined;
        expanded[0..24].* = key;
        var rcon: u8 = 1;
        var offset: usize = 24;
        while (offset < expanded.len) : (offset += 4) {
            var word = expanded[offset - 4 ..][0..4].*;
            if (offset % 24 == 0) {
                // Repeating RotWord in every column cancels ShiftRows in the
                // AES final round, leaving precisely SubWord.
                const rotated = [4]u8{ word[1], word[2], word[3], word[0] } ** 4;
                const sub = Block.fromBytes(&rotated).encryptLast(Block.fromBytes(&@as([16]u8, @splat(0)))).toBytes();
                word = sub[0..4].*;
                word[0] ^= rcon;
                rcon <<= 1; // AES-192 needs only the first eight constants.
            }
            for (word, 0..) |v, j| expanded[offset + j] = expanded[offset - 24 + j] ^ v;
        }
        var self: Aes192 = undefined;
        for (&self.keys, 0..) |*k, i| k.* = Block.fromBytes(expanded[i * 16 ..][0..16]);
        return self;
    }

    fn initDec(key: [24]u8) Aes192 {
        var self = initEnc(key);
        for (self.keys[1..12]) |*k| k.* = k.invMixColumns();
        return self;
    }

    fn encrypt(self: Aes192, dst: *[16]u8, src: *const [16]u8) void {
        var block = Block.fromBytes(src).xorBlocks(self.keys[0]);
        for (self.keys[1..12]) |k| block = block.encrypt(k);
        dst.* = block.encryptLast(self.keys[12]).toBytes();
    }

    fn decrypt(self: Aes192, dst: *[16]u8, src: *const [16]u8) void {
        var block = Block.fromBytes(src).xorBlocks(self.keys[12]);
        var i: usize = 12;
        while (i > 1) {
            i -= 1;
            block = block.decrypt(self.keys[i]);
        }
        dst.* = block.decryptLast(self.keys[0]).toBytes();
    }
};

pub fn transform(comptime encrypt: bool, key: []const u8, iv: *const [16]u8, input: []const u8, output: []u8) ![]u8 {
    return switch (key.len) {
        16 => cbc(aes.Aes128, encrypt, key[0..16].*, iv.*, input, output),
        24 => cbc(Aes192, encrypt, key[0..24].*, iv.*, input, output),
        32 => cbc(aes.Aes256, encrypt, key[0..32].*, iv.*, input, output),
        else => error.InvalidKeySize,
    };
}

fn cbc(comptime Cipher: type, comptime encrypt: bool, key: anytype, iv: [16]u8, input: []const u8, output: []u8) ![]u8 {
    if (!encrypt and (input.len == 0 or input.len % 16 != 0)) return error.InvalidCipherInput;
    const pad = 16 - input.len % 16;
    const size = if (encrypt) try std.math.add(usize, input.len, pad) else input.len;
    if (output.len < size) return error.NoSpaceLeft;
    const cipher = if (encrypt) Cipher.initEnc(key) else Cipher.initDec(key);
    var chain = iv;
    var offset: usize = 0;
    while (offset < size) : (offset += 16) {
        const dst = output[offset..][0..16];
        if (encrypt) {
            for (&chain, 0..) |*b, i| b.* ^= if (offset + i < input.len) input[offset + i] else @intCast(pad);
            cipher.encrypt(dst, &chain);
            chain = dst.*;
        } else {
            const block = input[offset..][0..16].*;
            cipher.decrypt(dst, &block);
            for (dst, chain) |*b, c| b.* ^= c;
            chain = block;
        }
    }
    if (encrypt) return output[0..size];
    const n = output[size - 1];
    var bad: u8 = @intFromBool(n == 0 or n > 16);
    for (0..16) |i| {
        const mask = @as(u8, 0) -% @as(u8, @intFromBool(i < n));
        bad |= (output[size - 1 - i] ^ n) & mask;
    }
    if (bad != 0) return error.InvalidCipherInput;
    return output[0 .. size - n];
}

test "CBC matches NIST SP 800-38A first block for every key size and rejects invalid padding" {
    var iv: [16]u8 = undefined;
    for (&iv, 0..) |*b, i| b.* = @intCast(i);
    var plain: [16]u8 = undefined;
    _ = try std.fmt.hexToBytes(&plain, "6bc1bee22e409f96e93d7e117393172a");
    inline for (.{ "2b7e151628aed2a6abf7158809cf4f3c", "8e73b0f7da0e6452c810f32b809079e562f8ead2522c6b7b", "603deb1015ca71be2b73aef0857d77811f352c073b6108d72d9810a30914dff4" }, .{ "7649abac8119b246cee98e9b12e9197d", "4f021db243bc633d7178183a9fa071e8", "f58c4c04d6e5f1ba779eabfb5f7bfbd6" }) |key_hex, expected_hex| {
        var key: [key_hex.len / 2]u8 = undefined;
        _ = try std.fmt.hexToBytes(&key, key_hex);
        var output: [32]u8 = undefined;
        var decoded: [32]u8 = undefined;
        const cipher = try transform(true, &key, &iv, &plain, &output);
        try std.testing.expectEqualStrings(expected_hex, &std.fmt.bytesToHex(cipher[0..16].*, .lower));
        try std.testing.expectEqualSlices(u8, &plain, try transform(false, &key, &iv, cipher, &decoded));
        output[15] ^= 16;
        try std.testing.expectError(error.InvalidCipherInput, transform(false, &key, &iv, cipher, &decoded));
    }
}
