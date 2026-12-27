//! Top-8 quote ladder, integer microprice and a single-producer single-consumer ring.

const std = @import("std");
const builtin = @import("builtin");
const parser = @import("parser.zig");
const Allocator = std.mem.Allocator;
const TickerMsg = parser.TickerMsg;
const fold = parser.fold;

pub const levels = 8;
const Side = [levels]i64;

/// Price of an empty slot. Its quantity is 0. `no_ask` is above every `Fixed9` price.
pub const no_bid: i64 = 0;
pub const no_ask: i64 = 0x7F7F_7F7F_7F7F_7F7F;

/// The last eight best quotes per side that newer quotes have not crossed, best first. This is not
/// market depth: a book ticker carries the top of the book only. 256 bytes, two 128-byte lines.
pub const FlatBook = extern struct {
    bid_px: Side align(128) = @splat(no_bid),
    bid_qty: Side = @splat(0),
    ask_px: Side = @splat(no_ask),
    ask_qty: Side = @splat(0),

    /// A book ticker states the best price of each side. Quotes at that price or better are stale
    /// and go away; the new quote goes on top, unless its quantity is 0.
    pub inline fn apply(b: *FlatBook, m: *const TickerMsg) void {
        var bids: usize = 0;
        var asks: usize = 0;
        for (b.bid_px) |px| bids += @intFromBool(px >= m.bid_px);
        for (b.ask_px) |px| asks += @intFromBool(px <= m.ask_px);
        const bid_gone = m.bid_qty == 0;
        const ask_gone = m.ask_qty == 0;
        replaceTop(&b.bid_px, bids, m.bid_px, bid_gone, no_bid);
        replaceTop(&b.bid_qty, bids, m.bid_qty, bid_gone, 0);
        replaceTop(&b.ask_px, asks, m.ask_px, ask_gone, no_ask);
        replaceTop(&b.ask_qty, asks, m.ask_qty, ask_gone, 0);
    }

    pub inline fn bestBidPx(b: *const FlatBook) i64 {
        return b.bid_px[0];
    }

    pub inline fn bestBidQty(b: *const FlatBook) i64 {
        return b.bid_qty[0];
    }

    pub inline fn bestAskPx(b: *const FlatBook) i64 {
        return b.ask_px[0];
    }

    pub inline fn bestAskQty(b: *const FlatBook) i64 {
        return b.ask_qty[0];
    }

    pub inline fn microprice(b: *const FlatBook) i64 {
        return computeMicroprice(b.bestBidPx(), b.bestBidQty(), b.bestAskPx(), b.bestAskQty());
    }

    /// Folds all 32 stored values, not only the top of the book.
    pub fn foldDepth(b: *const FlatBook, start: u64) u64 {
        var acc = start;
        for ([_]*const Side{ &b.bid_px, &b.bid_qty, &b.ask_px, &b.ask_qty }) |side| {
            for (side) |v| acc = fold(acc, @bitCast(v));
        }
        return acc;
    }
};
comptime {
    std.debug.assert(@sizeOf(FlatBook) == 256 and @alignOf(FlatBook) == 128);
}

/// Drops the first `stale` values and puts `value` in front of the rest, without a branch:
/// the result is an 8-wide window over `[_, old values.., empty..]`.
inline fn replaceTop(side: *Side, stale: usize, value: i64, remove: bool, comptime empty: i64) void {
    var window: [2 * levels + 1]i64 = [1]i64{value} ++ side.* ++ @as(Side, @splat(empty));
    window[stale] = value;
    side.* = window[stale + @intFromBool(remove) ..][0..levels].*;
}

/// Mid price weighted by the opposite quantity; 0 when the total quantity is not positive.
///
/// The definition, `(bid_px * ask_qty + ask_px * bid_qty) / (bid_qty + ask_qty)`, needs a
/// 128-bit division, which is a library call. For an ordinary book it equals
/// `bid_px + spread * bid_qty / (bid_qty + ask_qty)`: one 64-bit division.
pub inline fn computeMicroprice(bid_px: i64, bid_qty: i64, ask_px: i64, ask_qty: i64) i64 {
    const spread = ask_px -% bid_px;
    const none_negative = (bid_px | bid_qty | ask_px | ask_qty | spread) >= 0;
    const denom = @as(u64, @bitCast(bid_qty)) +% @as(u64, @bitCast(ask_qty));
    const num = @as(u128, @as(u64, @bitCast(spread))) * @as(u64, @bitCast(bid_qty));
    if (none_negative and denom != 0 and num >> 64 == 0) {
        return bid_px + @as(i64, @intCast(@as(u64, @truncate(num)) / denom));
    }
    return micropriceI128(bid_px, bid_qty, ask_px, ask_qty);
}

/// The definition, for every input.
pub noinline fn micropriceI128(bid_px: i64, bid_qty: i64, ask_px: i64, ask_qty: i64) i64 {
    @branchHint(.cold);
    const denom = @as(i128, bid_qty) + ask_qty;
    if (denom <= 0) return 0;
    const num = @as(i128, bid_px) * ask_qty + @as(i128, ask_px) * bid_qty;
    return @truncate(@divTrunc(num, denom));
}

pub const BookEvent = extern struct {
    update_id: u64,
    bid_px: i64,
    ask_px: i64,
    microprice: i64,

    pub inline fn foldInto(e: BookEvent, start: u64) u64 {
        var acc = fold(start, e.update_id);
        acc = fold(acc, @bitCast(e.bid_px));
        acc = fold(acc, @bitCast(e.ask_px));
        return fold(acc, @bitCast(e.microprice));
    }
};
comptime {
    std.debug.assert(@sizeOf(BookEvent) == 32);
}

const Index = std.atomic.Value(usize);

/// Makes everything done so far visible before the new index. A release store would be enough by
/// the memory model, but without the barrier the two-thread check read stale slots on GitHub's
/// arm64 runners (VMs on Neoverse N2 and V3; see docs/ARCHITECTURE.md). Zig has no fence builtin.
inline fn publish(index: *Index, value: usize) void {
    if (comptime builtin.cpu.arch == .aarch64) asm volatile ("dmb ish" ::: .{ .memory = true });
    index.store(value, .release);
}

/// Lock-free ring for exactly one producer thread and one consumer thread. The indices only
/// grow; `index % capacity` selects the slot.
pub fn SpscRing(comptime capacity: usize) type {
    comptime std.debug.assert(std.math.isPowerOfTwo(capacity));
    return extern struct {
        const Self = @This();

        /// Written by the producer only.
        producer: extern struct { write_idx: Index, cached_read: usize } align(128),
        /// Written by the consumer only.
        consumer: extern struct { read_idx: Index, cached_write: usize } align(128),
        slots: [capacity]BookEvent align(128),

        pub fn create(gpa: Allocator) !*Self {
            const ring = try gpa.create(Self);
            ring.producer = .{ .write_idx = .init(0), .cached_read = 0 };
            ring.consumer = .{ .read_idx = .init(0), .cached_write = 0 };
            return ring;
        }

        /// Producer thread only. Returns false when the ring is full.
        pub inline fn tryPush(r: *Self, event: BookEvent) bool {
            const w = r.producer.write_idx.load(.monotonic);
            if (w -% r.producer.cached_read == capacity) {
                r.producer.cached_read = r.consumer.read_idx.load(.acquire);
                if (w -% r.producer.cached_read == capacity) return false;
            }
            r.slots[w % capacity] = event;
            publish(&r.producer.write_idx, w +% 1);
            return true;
        }

        /// Consumer thread only. Returns null when the ring is empty.
        pub inline fn tryPop(r: *Self) ?BookEvent {
            const i = r.consumer.read_idx.load(.monotonic);
            if (i == r.consumer.cached_write) {
                r.consumer.cached_write = r.producer.write_idx.load(.acquire);
                if (i == r.consumer.cached_write) return null;
            }
            const event = r.slots[i % capacity];
            publish(&r.consumer.read_idx, i +% 1);
            return event;
        }
    };
}

pub const Ring = SpscRing(65_536);
comptime {
    std.debug.assert(@offsetOf(Ring, "consumer") - @offsetOf(Ring, "producer") >= 128);
    std.debug.assert(@offsetOf(Ring, "slots") - @offsetOf(Ring, "consumer") >= 128);
    std.debug.assert(@alignOf(Ring) == 128);
}
