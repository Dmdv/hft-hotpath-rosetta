//! 64-byte SIMD equality masks and iteration over their set bits.

const std = @import("std");
const builtin = @import("builtin");

const V16 = @Vector(16, u8);
const V32 = @Vector(32, u8);

/// Pairwise add. Written as shuffles plus `+`, the masked lanes share no bits, so LLVM turns the
/// add into an `or` and then needs three instructions. The `asm` keeps the single `addp`.
inline fn addp(a: V16, b: V16) V16 {
    return asm ("addp %[sum].16b, %[a].16b, %[b].16b"
        : [sum] "=w" (-> V16),
        : [a] "w" (a),
          [b] "w" (b),
    );
}

/// Bit `i` of the result is set when byte `i` of the block equals `needle`.
/// `p[0..64]` must be readable.
pub inline fn eqMask64(p: [*]const u8, needle: u8) u64 {
    if (comptime builtin.cpu.arch == .aarch64) {
        const weights: V16 = .{ 1, 2, 4, 8, 16, 32, 64, 128, 1, 2, 4, 8, 16, 32, 64, 128 };
        const zero: V16 = @splat(0);
        var lanes: [4]V16 = undefined;
        inline for (&lanes, 0..) |*lane, i| {
            const block: V16 = p[i * 16 ..][0..16].*;
            lane.* = @select(u8, block == @as(V16, @splat(needle)), weights, zero);
        }
        const abcd = addp(addp(lanes[0], lanes[1]), addp(lanes[2], lanes[3]));
        return @as(@Vector(2, u64), @bitCast(addp(abcd, abcd)))[0];
    }
    // On AVX2 each half is one `vpcmpeqb` and one `vpmovmskb`.
    const lo: V32 = p[0..32].*;
    const hi: V32 = p[32..64].*;
    const n: V32 = @splat(needle);
    const lo_mask: u32 = @bitCast(lo == n);
    const hi_mask: u32 = @bitCast(hi == n);
    return @as(u64, hi_mask) << 32 | lo_mask;
}

/// Portable reference for the SIMD version.
pub fn eqMask64Scalar(block: *const [64]u8, needle: u8) u64 {
    var mask: u64 = 0;
    for (block, 0..) |b, i| mask |= @as(u64, @intFromBool(b == needle)) << @intCast(i);
    return mask;
}

/// Quote positions in the first 128 bytes of a frame, in order, then 128 forever.
pub const QuoteIter = struct {
    w: u128,

    pub inline fn init(p: [*]const u8) QuoteIter {
        return .{ .w = @as(u128, eqMask64(p + 64, '"')) << 64 | eqMask64(p, '"') };
    }

    pub inline fn next(q: *QuoteIter) usize {
        const at: usize = @ctz(q.w);
        q.w &= q.w -% 1;
        return at;
    }

    pub inline fn skip(q: *QuoteIter, comptime n: usize) void {
        inline for (0..n) |_| q.w &= q.w -% 1;
    }
};
