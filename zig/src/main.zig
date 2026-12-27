//! Seven-stage market-data pipeline: self-verification and cost model.

const std = @import("std");
const book_ring = @import("book_ring.zig");
const checks = @import("checks.zig");
const containers = @import("containers.zig");
const parser = @import("parser.zig");
const simd = @import("simd.zig");
const Allocator = std.mem.Allocator;
const Checks = checks.Checks;
const Io = std.Io;
const PaddedStream = parser.PaddedStream;
const fold = parser.fold;

const cost_batch_msgs = 384;
const parity_msgs = 10_000;
const line_cap = 512;
const LineEnds = containers.InplaceVec(u32, line_cap);

/// State that outlives a batch: one book per symbol and the output ring.
const Pipeline = struct {
    books: [parser.num_symbols]book_ring.FlatBook,
    ring: *book_ring.Ring,

    fn init(gpa: Allocator) !Pipeline {
        return .{ .books = @splat(.{}), .ring = try .create(gpa) };
    }

    fn deinit(p: *Pipeline, gpa: Allocator) void {
        gpa.destroy(p.ring);
    }
};

/// Collects newline offsets from `from` on until the stream ends or the next block might not
/// fit into `ends`. Returns the position to continue from.
inline fn scanNewlines(s: *const PaddedStream, from: usize, ends: *LineEnds) usize {
    const bytes = s.bytes();
    var pos = from;
    while (pos < bytes.len and ends.len <= line_cap - 64) : (pos += 64) {
        var w = simd.eqMask64(bytes.ptr + pos, '\n');
        while (w != 0) : (w &= w - 1) ends.pushAssumeCapacity(@intCast(pos + @ctz(w)));
    }
    return pos;
}

const Depth = enum { scan, parse, book, microprice, ring };

/// Runs the pipeline up to `depth` over every newline-terminated frame.
inline fn run(comptime depth: Depth, comptime use_simd: bool, p: *Pipeline, s: *const PaddedStream) u64 {
    var acc = parser.fnv_basis;
    var pos: usize = 0;
    var start: usize = 0;
    while (pos < s.bytes().len) {
        var ends: LineEnds = undefined;
        ends.init();
        pos = scanNewlines(s, pos, &ends);
        for (ends.slice()) |end| {
            acc = if (depth == .scan) fold(acc, end) else step(depth, use_simd, p, s.frame(start, end), acc);
            start = end + 1;
        }
    }
    return acc;
}

/// Processes one frame. Every stage folds the whole message and then its own output, so no stage
/// lets the compiler drop a part of the parsing that another stage pays for.
inline fn step(comptime depth: Depth, comptime use_simd: bool, p: *Pipeline, frame: parser.Frame, start: u64) u64 {
    const parsed = if (use_simd) parser.parseTickerV2(frame) else parser.parseTickerV1(frame);
    const m = parsed orelse return fold(start, parser.rejected);
    const base = m.foldInto(start);
    if (depth == .parse) return base;

    const book = &p.books[m.symbol_id];
    book.apply(&m);
    if (depth == .book) {
        var acc = fold(base, @bitCast(book.bestBidPx()));
        acc = fold(acc, @bitCast(book.bestAskPx()));
        acc = fold(acc, @bitCast(book.bestBidQty()));
        return fold(acc, @bitCast(book.bestAskQty()));
    }
    const microprice = book.microprice();
    if (depth == .microprice) return fold(base, @bitCast(microprice));

    _ = p.ring.tryPush(.{
        .update_id = m.update_id,
        .bid_px = book.bestBidPx(),
        .ask_px = book.bestAskPx(),
        .microprice = microprice,
    });
    const event = p.ring.tryPop() orelse return fold(base, parser.rejected);
    return event.foldInto(base);
}

const Stage = struct {
    name: []const u8,
    call: *const fn (*Pipeline, *const PaddedStream) callconv(.c) u64,

    /// Exported and never inlined, so that `scripts/check-asm.sh` inspects exactly the code
    /// that is measured.
    fn init(comptime name: []const u8, comptime depth: Depth, comptime use_simd: bool) Stage {
        const f = struct {
            noinline fn call(p: *Pipeline, s: *const PaddedStream) callconv(.c) u64 {
                return run(depth, use_simd, p, s);
            }
        };
        @export(&f.call, .{ .name = "stage_" ++ name });
        return .{ .name = name, .call = &f.call };
    }
};

const stages = [7]Stage{
    .init("scan_newlines_v1", .scan, true),
    .init("parse_v1", .parse, false),
    .init("parse_v2", .parse, true),
    .init("parse_v2_book", .book, true),
    .init("parse_v2_book_microprice", .microprice, true),
    .init("full_v2_book_microprice_ring", .ring, true),
    .init("full_v1_book_microprice_ring", .ring, false),
};

const Golden = struct {
    msgs: usize,
    bytes: usize,
    fixture_hash: u64,
    sums: [stages.len]u64,
    depth: u64,

    fn compute(c: *Checks, gpa: Allocator, n_msgs: usize) !Golden {
        const s = try parser.generateSyntheticStream(gpa, n_msgs);
        defer s.deinit(gpa);
        var g: Golden = undefined;
        for (stages, &g.sums) |stage, *sum| {
            var p: Pipeline = try .init(gpa);
            defer p.deinit(gpa);
            sum.* = stage.call(&p, &s);
            c.check(stage.call(&p, &s) == sum.*, "stage: second pass is identical");
            g.depth = parser.fnv_basis;
            for (&p.books) |*book| g.depth = book.foldDepth(g.depth);
        }
        c.check(g.sums[1] == g.sums[2], "stage: parse_v1 equals parse_v2");
        c.check(g.sums[5] == g.sums[6], "stage: full_v2 equals full_v1");
        g.msgs = n_msgs;
        g.bytes = s.bytes().len;
        g.fixture_hash = parser.fnv1a64(s.bytes());
        return g;
    }

    pub fn format(g: Golden, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("{{\"msgs\":{d},\"bytes\":{d},\"fixture_hash\":\"0x{x:0>16}\",\"parity_checksum\":{{", .{
            g.msgs, g.bytes, g.fixture_hash,
        });
        for (stages, g.sums, 0..) |stage, sum, i| {
            try w.print("{s}\"{s}\":\"0x{x:0>16}\"", .{ if (i == 0) "" else ",", stage.name, sum });
        }
        try w.writeAll("}}");
    }
};

/// The checksum of every stage, each on a fresh pipeline.
fn runStages(gpa: Allocator, s: *const PaddedStream) Allocator.Error![7]u64 {
    var sums: [7]u64 = undefined;
    for (stages, &sums) |stage, *sum| {
        var p: Pipeline = try .init(gpa);
        defer p.deinit(gpa);
        sum.* = stage.call(&p, s);
    }
    return sums;
}

fn verify(gpa: Allocator, out: *Io.Writer) !u8 {
    var c: Checks = .{};
    checks.checkContainers(&c);
    const ladder = try checks.checkBookRing(&c, gpa);
    const stream = try parser.generateSyntheticStream(gpa, parity_msgs);
    defer stream.deinit(gpa);
    const mutations = try checks.checkParser(&c, gpa, &stream);
    try checks.checkStreams(&c, gpa, runStages);
    const parity: Golden = try .compute(&c, gpa, parity_msgs);
    const batch: Golden = try .compute(&c, gpa, cost_batch_msgs);
    try out.print("{{\"lang\":\"zig\",\"verify\":\"{s}\",\"checks_passed\":{d},\"checks_failed\":{d}," ++
        "\"parity\":{f},\"batch\":{f},\"book_depth_checksum\":\"0x{x:0>16}\"," ++
        "\"crossed_book_checksum\":\"0x{x:0>16}\",\"mutation_checksum\":\"0x{x:0>16}\"}}\n", .{
        if (c.failed == 0) "pass" else "fail", c.passed, c.failed, parity, batch, parity.depth, ladder, mutations,
    });
    return @intFromBool(c.failed != 0);
}

const BenchArgs = struct {
    runs: u64 = 1,
    iters: u64 = 2_000,
    warmup_ms: u64 = 40,
    json: bool = false,

    fn parse(args: []const [:0]const u8) ?BenchArgs {
        var parsed: BenchArgs = .{};
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            if (std.mem.eql(u8, args[i], "--json")) {
                parsed.json = true;
                continue;
            }
            const slot = if (std.mem.eql(u8, args[i], "--runs"))
                &parsed.runs
            else if (std.mem.eql(u8, args[i], "--iters"))
                &parsed.iters
            else if (std.mem.eql(u8, args[i], "--warmup-ms"))
                &parsed.warmup_ms
            else
                return null;
            i += 1;
            if (i == args.len) return null;
            slot.* = parser.parseUintV1(args[i]) orelse return null;
        }
        return if (parsed.iters > 0) parsed else null;
    }
};

fn nowNs(io: Io) u64 {
    return @intCast(Io.Timestamp.now(io, .awake).nanoseconds);
}

fn bench(gpa: Allocator, io: Io, out: *Io.Writer, args: BenchArgs) !u8 {
    const s = try parser.generateSyntheticStream(gpa, cost_batch_msgs);
    defer s.deinit(gpa);
    var p: Pipeline = try .init(gpa);
    defer p.deinit(gpa);
    const msgs = args.iters * cost_batch_msgs;
    for (0..args.runs) |r| {
        for (stages) |stage| {
            const warmup_end = nowNs(io) + args.warmup_ms * std.time.ns_per_ms;
            const expected = stage.call(&p, &s);
            while (nowNs(io) < warmup_end) std.mem.doNotOptimizeAway(stage.call(&p, &s));
            var stable = true;
            const start = nowNs(io);
            for (0..args.iters) |_| {
                std.mem.doNotOptimizeAway(&p);
                std.mem.doNotOptimizeAway(&s);
                stable = stage.call(&p, &s) == expected and stable;
            }
            const ns = nowNs(io) - start;
            if (!stable) {
                std.debug.print("FAIL {s}: checksum changed between iterations\n", .{stage.name});
                return 1;
            }
            const per_msg = @as(f64, @floatFromInt(ns)) / @as(f64, @floatFromInt(msgs));
            if (args.json) {
                try out.print("{{\"lang\":\"zig\",\"run\":{d},\"stage\":\"{s}\",\"msgs\":{d},\"elapsed_ns\":{d}," ++
                    "\"ns_per_msg\":{d:.4},\"checksum\":\"0x{x:0>16}\"}}\n", .{ r + 1, stage.name, msgs, ns, per_msg, expected });
            } else {
                try out.print("zig   run {d:>2}  {s:<30} {d:>8.3} ns/msg\n", .{ r + 1, stage.name, per_msg });
            }
        }
    }
    return 0;
}

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var buffer: [4096]u8 = undefined;
    // Streaming, because positional writes would overwrite a file opened with `>>`.
    var stdout: Io.File.Writer = .initStreaming(.stdout(), init.io, &buffer);
    const out = &stdout.interface;
    defer out.flush() catch {};
    const mode = if (args.len > 1) args[1] else "";
    if (std.mem.eql(u8, mode, "--verify") and args.len == 2) return verify(init.gpa, out);
    if (std.mem.eql(u8, mode, "--bench")) {
        if (BenchArgs.parse(args[2..])) |parsed| return bench(init.gpa, init.io, out, parsed);
    }
    std.debug.print("usage: --verify | --bench [--runs R] [--iters I] [--warmup-ms W] [--json]\n", .{});
    return 2;
}

// The same checks as `--verify`, with runtime safety and leak detection.

test "containers" {
    var c: Checks = .{};
    checks.checkContainers(&c);
    try std.testing.expect(c.passed > 0 and c.failed == 0);
}

test "book_ring" {
    var c: Checks = .{};
    _ = try checks.checkBookRing(&c, std.testing.allocator);
    try std.testing.expect(c.passed > 0 and c.failed == 0);
}

test "parser" {
    var c: Checks = .{};
    const stream = try parser.generateSyntheticStream(std.testing.allocator, parity_msgs);
    defer stream.deinit(std.testing.allocator);
    _ = try checks.checkParser(&c, std.testing.allocator, &stream);
    try std.testing.expect(c.passed > 0 and c.failed == 0);
}

test "stages" {
    var c: Checks = .{};
    try checks.checkStreams(&c, std.testing.allocator, runStages);
    _ = try Golden.compute(&c, std.testing.allocator, parity_msgs);
    try std.testing.expect(c.passed > 0 and c.failed == 0);
}
