//! Self-checks of all modules, and the functions that `scripts/check-asm.sh` disassembles.
//!
//! The three languages run the same list of checks, so their counts must be equal.

const std = @import("std");
const book_ring = @import("book_ring.zig");
const containers = @import("containers.zig");
const parser = @import("parser.zig");
const simd = @import("simd.zig");
const Allocator = std.mem.Allocator;
const BookEvent = book_ring.BookEvent;
const FixedHive = containers.FixedHive;
const FlatBook = book_ring.FlatBook;
const Frame = parser.Frame;
const InplaceVec = containers.InplaceVec;
const PaddedStream = parser.PaddedStream;
const Ring = book_ring.Ring;
const SplitMix64 = parser.SplitMix64;
const TickerMsg = parser.TickerMsg;
const fold = parser.fold;
const levels = book_ring.levels;
const no_ask = book_ring.no_ask;
const no_bid = book_ring.no_bid;
const Side = [levels]i64;

/// Counts checks and reports the ones that fail.
pub const Checks = struct {
    passed: u32 = 0,
    failed: u32 = 0,

    pub fn check(c: *Checks, ok: bool, what: []const u8) void {
        if (ok) {
            c.passed += 1;
        } else {
            c.failed += 1;
            std.debug.print("FAIL {s}\n", .{what});
        }
    }
};

// Exported and never inlined, so that `scripts/check-asm.sh` can find them.
comptime {
    for (.{
        "probe_inplace_vec_init",  "probe_parse_fixed9_v2", "probe_parse_ticker_v2",
        "probe_book_apply",        "probe_ring_push",       "control_zeroed_init",
        "control_heap_allocation", "control_indirect_call",
    }) |name| @export(&@field(@This(), name), .{ .name = name });
}

// Probes. `check-asm.sh` lists every call they make. None may leave the documented fallbacks.

noinline fn probe_inplace_vec_init(out: *u64) callconv(.c) usize {
    var v: InplaceVec(u64, 512) = undefined;
    v.init();
    v.push(out.*) catch unreachable;
    std.mem.doNotOptimizeAway(&v);
    var sum: u64 = 0;
    for (v.slice()) |x| sum += x;
    out.* = sum;
    return v.len;
}

noinline fn probe_parse_fixed9_v2(p: [*]const u8, len: usize, out: *i64) callconv(.c) bool {
    out.* = parser.parseFixed9V2(p[0..len]) orelse return false;
    return true;
}

noinline fn probe_parse_ticker_v2(frame: *const Frame, out: *TickerMsg) callconv(.c) bool {
    out.* = parser.parseTickerV2(frame.*) orelse return false;
    return true;
}

noinline fn probe_book_apply(book: *FlatBook, m: *const TickerMsg) callconv(.c) void {
    book.apply(m);
}

noinline fn probe_ring_push(ring: *Ring, event: *const BookEvent) callconv(.c) bool {
    return ring.tryPush(event.*);
}

// Controls. `check-asm.sh` must reject each of them, which proves that its rules can fail.

noinline fn control_zeroed_init(out: *u64) callconv(.c) usize {
    var v: [512]u64 = @splat(0);
    v[0] = out.*;
    std.mem.doNotOptimizeAway(&v);
    out.* = v[0];
    return v.len;
}

noinline fn control_heap_allocation(n: usize) callconv(.c) usize {
    const v = std.heap.page_allocator.alloc(u64, n) catch return 0;
    defer std.heap.page_allocator.free(v);
    std.mem.doNotOptimizeAway(v.ptr);
    return 1;
}

noinline fn control_indirect_call(f: *const fn (usize) callconv(.c) usize, n: usize) callconv(.c) usize {
    return f(n) + 1;
}

fn addOne(n: usize) callconv(.c) usize {
    return n + 1;
}

pub fn checkContainers(c: *Checks) void {
    const eql = std.mem.eql;
    var v: InplaceVec(u32, 4) = undefined;
    v.init();
    c.check(v.pop() == null, "inplace_vec: pop on empty fails");
    for (0..4) |i| c.check(!std.meta.isError(v.push(@intCast(i))), "inplace_vec: push below capacity");
    c.check(std.meta.isError(v.push(9)), "inplace_vec: push at capacity fails");
    c.check(eql(u32, v.slice(), &.{ 0, 1, 2, 3 }), "inplace_vec: contents");
    c.check(v.pop() == 3 and v.len == 3, "inplace_vec: pop");
    c.check(!std.meta.isError(v.push(7)), "inplace_vec: push after pop");
    c.check(eql(u32, v.slice(), &.{ 0, 1, 2, 7 }), "inplace_vec: slot reuse");
    v.clear();
    c.check(v.slice().len == 0, "inplace_vec: clear");

    var h: FixedHive(u64, 64) = .{};
    for (0..64) |i| c.check((h.insert(100 + i) catch 99) == i, "hive: fill in order");
    c.check(std.meta.isError(h.insert(1)), "hive: insert when full fails");
    for ([_]usize{ 41, 3, 17 }) |slot| {
        c.check(h.erase(slot) == 100 + slot, "hive: erase");
        c.check(h.erase(slot) == null, "hive: double erase fails");
        c.check(h.get(slot) == null, "hive: erased slot is empty");
    }
    c.check(h.len() == 61, "hive: length after erase");
    var stable = true;
    for (0..64) |s| {
        if (s == 41 or s == 3 or s == 17) continue;
        stable = stable and h.get(s) != null and h.get(s).?.* == 100 + s;
    }
    c.check(stable, "hive: others stay put");
    c.check((h.insert(7) catch 99) == 3, "hive: lowest free slot is reused");
    c.check(h.get(64) == null, "hive: out-of-range handle");

    // The other two languages count the destructor calls of owning elements here.
    const Plain = struct { price: i64, pair: [2]?u32 };
    const Owner = struct { inner: ?struct { list: std.array_list.Managed(u8) } };
    c.check(comptime containers.isPlainData(Plain), "containers: plain data is accepted");
    c.check(comptime !containers.isPlainData(Owner), "containers: a type with a deinit is rejected");

    var a: u64 = 5;
    var b: u64 = 5;
    c.check(probe_inplace_vec_init(&a) == 1 and a == 5, "probe: init");
    c.check(control_zeroed_init(&b) == 512 and b == 5, "control: init");
    c.check(control_heap_allocation(4) == 1, "control: allocation");
    var next: *const fn (usize) callconv(.c) usize = &addOne;
    std.mem.doNotOptimizeAway(&next);
    c.check(control_indirect_call(next, 1) == 3, "control: indirect call");
}

fn checkMasks(c: *Checks) void {
    var buf: [64 + 16]u8 = @splat(0);
    for (0..16) |offset| {
        var ok = true;
        for (0..64) |bit| {
            buf[offset + bit] = '"';
            ok = ok and simd.eqMask64(buf[offset..].ptr, '"') == @as(u64, 1) << @intCast(bit);
            buf[offset + bit] = 0;
        }
        c.check(ok, "eq_mask_64: single bit at every position");
    }
    var rng: SplitMix64 = .{ .state = parser.seed };
    var ok = true;
    for (0..1_000) |_| {
        var block: [64]u8 = undefined;
        for (&block) |*b| b.* = '"' ^ @as(u8, @intCast(rng.next() & 0x81));
        ok = ok and simd.eqMask64(&block, '"') == simd.eqMask64Scalar(&block, '"');
    }
    c.check(ok, "eq_mask_64: equals the scalar reference");
}

fn checkFixed9(c: *Checks) void {
    const accept = [_]struct { []const u8, i64 }{
        .{ "0", 0 },                                    .{ "7", 7_000_000_000 },
        .{ "0.00000001", 10 },                          .{ "0.000000001", 1 },
        .{ "1.5", 1_500_000_000 },                      .{ "1.25", 1_250_000_000 },
        .{ "1.125", 1_125_000_000 },                    .{ "1.0625", 1_062_500_000 },
        .{ "1.03125", 1_031_250_000 },                  .{ "1.015625", 1_015_625_000 },
        .{ "1.0078125", 1_007_812_500 },                .{ "1.00390625", 1_003_906_250 },
        .{ "1.001953125", 1_001_953_125 },              .{ "67420.12500000", 67_420_125_000_000 },
        .{ "1234567.12345678", 1_234_567_123_456_780 }, .{ "12345678.12345678", 12_345_678_123_456_780 },
        .{ "000000001.10000000", 1_100_000_000 },       .{ "999999999.999999999", 999_999_999_999_999_999 },
    };
    const reject = [_][]const u8{
        "",            ".",                   ".5",           "5.",          "-1",
        "+1",          " 1",                  "1 ",           "1.2.3",       "1e5",
        "1234567890",  "1234567890.00000000", "1.0000000001", "1a.00000000", "12.0000000a",
        "1/.00000000", "1:.00000000",         "1.0000000/",   "1.0000000:",  "\xB1.00000000",
    };
    for (accept) |case| {
        var v2: i64 = -1;
        const ok = probe_parse_fixed9_v2(case[0].ptr, case[0].len, &v2);
        c.check(parser.parseFixed9V1(case[0]) == case[1] and ok and v2 == case[1], "fixed9: accepted value");
    }
    for (reject) |text| {
        const none = parser.parseFixed9V1(text) == null and parser.parseFixed9V2(text) == null;
        c.check(none, "fixed9: malformed text is rejected");
    }
    var rng: SplitMix64 = .{ .state = parser.seed };
    var buf: [32]u8 = undefined;
    var ok = true;
    for (0..20_000) |i| {
        const value = rng.next() % (parser.fixed9_scale * parser.pow10[i % 10]);
        for ([_]u64{ value, value / 10 * 10 }, [_]bool{ true, false }) |v, shortest| {
            const text = parser.formatFixed9(&buf, v, shortest);
            const expected: i64 = @intCast(v);
            ok = ok and parser.parseFixed9V1(text) == expected and parser.parseFixed9V2(text) == expected;
        }
    }
    c.check(ok, "fixed9: format and parse round trip");
}

/// Parses `text` with both parsers; they must agree whatever the input is.
fn parseBoth(c: *Checks, gpa: Allocator, text: []const u8) !?TickerMsg {
    const s: PaddedStream = try .init(gpa, text);
    defer s.deinit(gpa);
    const frame = s.frame(0, text.len);
    var m: TickerMsg = .{};
    const v2 = if (probe_parse_ticker_v2(&frame, &m)) m else null;
    c.check(std.meta.eql(parser.parseTickerV1(frame), v2), "ticker: v1 and v2 agree");
    return v2;
}

fn checkTicker(c: *Checks, gpa: Allocator) !void {
    var members = [7][]const u8{
        "\"u\":10000001",       "\"s\":\"SYM07\"",          "\"b\":\"67420.12500000\"",
        "\"B\":\"1.25000000\"", "\"a\":\"67420.37500000\"", "\"A\":\"0.87500000\"",
        "\"T\":1700000000001",
    };
    var expected: TickerMsg = .{
        .update_id = 10_000_001,
        .ts_ms = 1_700_000_000_001,
        .bid_px = 67_420_125_000_000,
        .bid_qty = 1_250_000_000,
        .ask_px = 67_420_375_000_000,
        .ask_qty = 875_000_000,
        .symbol_id = 7,
    };
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var good: []const u8 = "";
    for (0..members.len) |turn| {
        const joined = try std.mem.join(arena, ",", &members);
        const text = try std.fmt.allocPrint(arena, "{{{s}}}", .{joined});
        c.check(std.meta.eql(try parseBoth(c, gpa, text), expected), "ticker: any key order");
        if (turn == 0) good = text;
        std.mem.rotate([]const u8, &members, 1);
    }
    for (0..good.len) |cut| {
        // The next frame follows, so its quotes and digits are in the parse window.
        const text = try std.fmt.allocPrint(arena, "{s}\n{s}\n", .{ good[0..cut], good });
        const s: PaddedStream = try .init(arena, text);
        const frame = s.frame(0, cut);
        const none = parser.parseTickerV1(frame) == null and parser.parseTickerV2(frame) == null;
        c.check(none, "ticker: truncated frame is rejected");
    }
    for ([_][2][]const u8{
        .{ "SYM07", "SYM16" },
        .{ "SYM07", "SYM7" },
        .{ "SYM07", "BTC07" },
        .{ "\"b\"", "\"c\"" },
        .{ "\"B\"", "\"b\"" },
        .{ "10000001", "\"10000001\"" },
        .{ "10000001", "" },
        .{ "\"0.87500000\"", "0.87500000" },
        .{ "1700000000001", "1700000000001234567" },
        .{ "1700000000001}", "1700000000001}}" },
        .{ ",\"T\":1700000000001", "" },
        .{ "}", ",\"T\":1700000000001}" },
        .{ ",\"a\"", ", \"a\"" },
        .{ "67420.12500000", "-7420.12500000" },
    }) |edit| {
        const text = try std.mem.replaceOwned(u8, arena, good, edit[0], edit[1]);
        c.check(try parseBoth(c, gpa, text) == null, "ticker: malformed frame is rejected");
    }
    var wide = try std.mem.replaceOwned(u8, arena, good, "10000001", "123456789012345678");
    wide = try std.mem.replaceOwned(u8, arena, wide, "1700000000001", "123456789012345678");
    wide = try std.mem.replaceOwned(u8, arena, wide, "1.25000000", "123456789.123456789");
    expected.update_id = 123_456_789_012_345_678;
    expected.ts_ms = 123_456_789_012_345_678;
    expected.bid_qty = 123_456_789_123_456_789;
    c.check(std.meta.eql(try parseBoth(c, gpa, wide), expected), "ticker: frame above 128 bytes");
}

/// Random edits of valid frames. Returns a checksum over every verdict, so that the three
/// languages can prove they accept and reject exactly the same inputs.
fn checkMutations(c: *Checks, gpa: Allocator, frames: []const []const u8) !u64 {
    const alphabet: *const [32]u8 = "\"{}:,.0123456789usbBaATSYM-+ e\n\x00";
    var rng: SplitMix64 = .{ .state = parser.seed };
    var acc = parser.fnv_basis;
    var accepted: u32 = 0;
    var agree = true;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    for (0..20_000) |n| {
        text.clearRetainingCapacity();
        try text.appendSlice(gpa, frames[n % 384]);
        for (0..1 + rng.next() % 3) |_| {
            const at = rng.next() % text.items.len;
            const byte = alphabet[rng.next() & 31];
            switch (rng.next() % 4) {
                0 => _ = text.orderedRemove(at),
                1 => try text.insert(gpa, at, byte),
                else => text.items[at] = byte,
            }
        }
        const len = text.items.len;
        try text.append(gpa, '\n');
        try text.appendSlice(gpa, frames[(n + 1) % 384]);
        const s: PaddedStream = try .init(gpa, text.items);
        defer s.deinit(gpa);
        const v1 = parser.parseTickerV1(s.frame(0, len));
        const v2 = parser.parseTickerV2(s.frame(0, len));
        agree = agree and std.meta.eql(v1, v2);
        accepted += @intFromBool(v2 != null);
        acc = if (v2) |m| m.foldInto(acc) else fold(acc, parser.rejected);
    }
    c.check(agree, "mutations: v1 and v2 agree on every input");
    c.check(accepted >= 1_000 and accepted < 19_000, "mutations: inputs are both accepted and rejected");
    return acc;
}

/// Returns the checksum of the mutation test.
pub fn checkParser(c: *Checks, gpa: Allocator, stream: *const PaddedStream) !u64 {
    c.check(parser.fnv1a64("") == parser.fnv_basis, "fnv1a: empty input");
    c.check(parser.fnv1a64("foobar") == 0x8594_4171_F739_67E8, "fnv1a: published test vector");
    checkMasks(c);
    checkFixed9(c);
    try checkTicker(c, gpa);
    var frames: std.ArrayList([]const u8) = .empty;
    defer frames.deinit(gpa);
    var fast = true;
    var start: usize = 0;
    // `PaddedStream` guarantees that the last frame ends with a newline too.
    while (std.mem.findScalarPos(u8, stream.bytes(), start, '\n')) |end| : (start = end + 1) {
        const frame = stream.frame(start, end);
        const msg = parser.parseTickerFast(frame);
        fast = fast and msg != null and std.meta.eql(msg, parser.parseTickerV1(frame));
        try frames.append(gpa, frame.text());
    }
    c.check(fast, "ticker: the fast path takes every stream frame");
    return checkMutations(c, gpa, frames.items);
}

fn ticker(bid_px: i64, bid_qty: i64, ask_px: i64, ask_qty: i64) TickerMsg {
    return .{ .bid_px = bid_px, .bid_qty = bid_qty, .ask_px = ask_px, .ask_qty = ask_qty };
}

fn checkBook(c: *Checks) u64 {
    const eql = std.mem.eql;
    var b: FlatBook = .{};
    c.check(b.microprice() == 0, "book: empty book has no microprice");
    for (1..11) |n| {
        const i: i64 = @intCast(n);
        probe_book_apply(&b, &ticker(100 + i, i, 200 - i, 10 * i));
    }
    const bids: Side = .{ 110, 109, 108, 107, 106, 105, 104, 103 };
    const asks: Side = .{ 190, 191, 192, 193, 194, 195, 196, 197 };
    c.check(eql(i64, &b.bid_px, &bids), "book: bids descend, ninth quote is gone");
    c.check(eql(i64, &b.ask_px, &asks), "book: asks ascend, ninth quote is gone");
    c.check(eql(i64, &b.bid_qty, &.{ 10, 9, 8, 7, 6, 5, 4, 3 }), "book: bid quantities");
    c.check(eql(i64, &b.ask_qty, &.{ 100, 90, 80, 70, 60, 50, 40, 30 }), "book: ask quantities");

    b.apply(&ticker(110, 77, 190, 88));
    c.check(eql(i64, &b.bid_px, &bids) and eql(i64, &b.ask_px, &asks), "book: same price");
    c.check(eql(i64, b.bid_qty[0..2], &.{ 77, 9 }), "book: quantity is replaced");

    b.apply(&ticker(107, 5, 193, 6));
    const bids_left: Side = .{ 107, 106, 105, 104, 103, no_bid, no_bid, no_bid };
    const asks_left: Side = .{ 193, 194, 195, 196, 197, no_ask, no_ask, no_ask };
    c.check(eql(i64, &b.bid_px, &bids_left), "book: better bids are stale");
    c.check(eql(i64, &b.ask_px, &asks_left), "book: better asks are stale");

    b.apply(&ticker(107, 0, 194, 0));
    c.check(b.bestBidPx() == 106, "book: quantity 0 removes the bid");
    c.check(b.bestAskPx() == 195, "book: quantity 0 removes the ask");
    b.apply(&ticker(1, 0, 1_000, 0));
    c.check(std.mem.allEqual(i64, &b.bid_qty, 0), "book: all bids removed");
    c.check(std.mem.allEqual(i64, &b.ask_qty, 0), "book: all asks removed");
    c.check(b.microprice() == 0, "book: emptied book has no microprice");

    // Reference model: a sorted list with the same rule, written without the window trick. Both
    // sides draw from the same prices, so about half of the tickers are crossed.
    var rng: SplitMix64 = .{ .state = parser.seed };
    b = .{};
    var model: [2]Model = .{ .{ .empty = no_bid }, .{ .empty = no_ask } };
    var acc = parser.fnv_basis;
    var crossed: u32 = 0;
    var ok = true;
    for (0..20_000) |_| {
        var draw: [4]i64 = undefined;
        for (&draw, [_]u64{ 40, 5, 40, 5 }) |*d, n| d.* = @intCast(rng.next() % n);
        const m = ticker(1 + draw[0], draw[1], 1 + draw[2], draw[3]);
        crossed += @intFromBool(m.bid_px >= m.ask_px);
        b.apply(&m);
        model[0].apply(m.bid_px, m.bid_qty);
        model[1].apply(m.ask_px, m.ask_qty);
        ok = ok and model[0].equals(&b.bid_px, &b.bid_qty) and model[1].equals(&b.ask_px, &b.ask_qty);
        acc = fold(b.foldDepth(acc), @bitCast(b.microprice()));
    }
    c.check(ok, "book: equals the reference model");
    const both_kinds = crossed >= 5_000 and crossed < 15_000;
    c.check(both_kinds, "book: crossed and uncrossed tickers were drawn");
    return acc;
}

/// One side of the reference book, best level last.
const Model = struct {
    empty: i64,
    list: [levels + 1][2]i64 = undefined,
    len: usize = 0,

    fn apply(m: *Model, px: i64, qty: i64) void {
        while (m.len > 0) : (m.len -= 1) {
            const best = m.list[m.len - 1][0];
            if (if (m.empty == no_bid) best < px else best > px) break;
        }
        if (qty == 0) return;
        m.list[m.len] = .{ px, qty };
        m.len += 1;
        if (m.len > levels) {
            for (1..m.len) |i| m.list[i - 1] = m.list[i];
            m.len = levels;
        }
    }

    fn equals(m: *const Model, px: *const Side, qty: *const Side) bool {
        for (px, qty, 0..) |p, q, i| {
            const level: [2]i64 = if (i < m.len) m.list[m.len - 1 - i] else .{ m.empty, 0 };
            if (level[0] != p or level[1] != q) return false;
        }
        return true;
    }
};

fn checkMicroprice(c: *Checks) void {
    const max = 999_999_999_999_999_999;
    for ([_][5]i64{
        .{ 100, 0, 200, 0, 0 },
        .{ 100, -5, 200, 5, 0 },
        .{ 100, 1, 200, 1, 150 },
        .{ 100, 3, 200, 1, 175 },
        .{ 100, 1, 200, 2, 133 },
        .{ 100, 0, 200, 5, 100 },
        .{ max - 2, max, max, max, max - 1 },
    }) |t| {
        c.check(book_ring.computeMicroprice(t[0], t[1], t[2], t[3]) == t[4], "microprice: expected value");
    }
    var rng: SplitMix64 = .{ .state = parser.seed };
    var ok = true;
    for (0..20_000) |_| {
        // Magnitudes from 1 to 63 bits, so both the 64-bit and the 128-bit path run.
        var v: [4]i64 = undefined;
        for (&v) |*x| {
            const shift: u6 = @intCast(1 + rng.next() % 63);
            x.* = @intCast(rng.next() >> shift);
        }
        ok = ok and book_ring.computeMicroprice(v[0], v[2], v[1], v[3]) == book_ring.micropriceI128(v[0], v[2], v[1], v[3]);
    }
    c.check(ok, "microprice: equals the 128-bit definition");
}

fn nthEvent(i: u64) BookEvent {
    const n: i64 = @intCast(i);
    return .{ .update_id = i, .bid_px = n * 3, .ask_px = n * 5, .microprice = ~n };
}

fn pops(ring: *Ring, i: u64) bool {
    return std.meta.eql(ring.tryPop(), nthEvent(i));
}

const events = 1_000_000;

fn produce(ring: *Ring) void {
    for (0..events) |i| {
        while (!ring.tryPush(nthEvent(i))) std.atomic.spinLoopHint();
    }
}

fn checkRing(c: *Checks, gpa: Allocator) !void {
    const ring: *Ring = try .create(gpa);
    defer gpa.destroy(ring);
    c.check(ring.tryPop() == null, "ring: pop on empty fails");
    var ok = true;
    for (0..3) |lap| {
        // Start every lap off the slot boundary, so the fill wraps around.
        for (0..1_000 * lap) |i| ok = ring.tryPush(nthEvent(i)) and pops(ring, i) and ok;
        for (0..65_536) |i| ok = probe_ring_push(ring, &nthEvent(i)) and ok;
        ok = !ring.tryPush(nthEvent(0)) and ok;
        for (0..65_536) |i| ok = pops(ring, i) and ok;
        ok = ring.tryPop() == null and ok;
    }
    c.check(ok, "ring: fill, reject, drain and wrap around");

    const producer: std.Thread = try .spawn(.{}, produce, .{ring});
    // Drains everything even after a mismatch, so the producer can always finish.
    var ordered = true;
    for (0..events) |i| {
        const got = while (true) {
            if (ring.tryPop()) |e| break e;
            std.atomic.spinLoopHint();
        };
        ordered = std.meta.eql(got, nthEvent(i)) and ordered;
    }
    producer.join();
    c.check(ordered, "ring: two threads, one million events in order");
}

/// Returns the checksum of the random ladder updates.
pub fn checkBookRing(c: *Checks, gpa: Allocator) !u64 {
    const ladder = checkBook(c);
    checkMicroprice(c);
    try checkRing(c, gpa);
    return ladder;
}

/// A stream without its final newline gives the same frames as the complete one, in every stage.
/// `stages` runs all of them and returns their checksums.
pub fn checkStreams(
    c: *Checks,
    gpa: Allocator,
    comptime stages: fn (Allocator, *const PaddedStream) Allocator.Error![7]u64,
) !void {
    const full = try parser.generateSyntheticStream(gpa, 3);
    defer full.deinit(gpa);
    const bytes = full.bytes();
    const cut: PaddedStream = try .init(gpa, bytes[0 .. bytes.len - 1]);
    defer cut.deinit(gpa);
    c.check(std.mem.eql(u8, cut.bytes(), bytes), "stream: a missing newline is added");
    for (try stages(gpa, &cut), try stages(gpa, &full)) |a, b| {
        c.check(a == b, "stream: the last frame is not lost");
    }
    const empty: PaddedStream = try .init(gpa, "");
    defer empty.deinit(gpa);
    c.check(empty.bytes().len == 0, "stream: empty stays empty");
    const none = try stages(gpa, &empty);
    c.check(std.mem.allEqual(u64, &none, parser.fnv_basis), "stream: an empty stream has no frames");
    const line: PaddedStream = try .init(gpa, "\n");
    defer line.deinit(gpa);
    const blank = try stages(gpa, &line);
    const rejected = std.mem.allEqual(u64, blank[1..], fold(parser.fnv_basis, parser.rejected));
    c.check(rejected, "stream: an empty line is one rejected frame");
}
