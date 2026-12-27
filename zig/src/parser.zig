//! Synthetic feed generator, and the scalar (`v1`) and SIMD/SWAR (`v2`) parsers.

const std = @import("std");
const simd = @import("simd.zig");
const Allocator = std.mem.Allocator;

comptime {
    std.debug.assert(@import("builtin").cpu.arch.endian() == .little);
}

/// Zero bytes in front of the stream, so the byte before any frame is readable.
pub const pad_front = 64;
/// Bytes readable from every frame start: two 64-byte blocks plus slack for word loads.
pub const parse_window = 192;
pub const num_symbols = 16;
pub const fixed9_scale = 1_000_000_000;
pub const seed: u64 = 0x524F_5345_5454_4131;
/// Folded instead of a message when a frame is rejected.
pub const rejected: u64 = std.math.maxInt(u64);

pub const pow10: [10]u64 = table: {
    var t: [10]u64 = @splat(1);
    for (1..10) |i| t[i] = t[i - 1] * 10;
    break :table t;
};

pub const fnv_basis: u64 = 0xCBF2_9CE4_8422_2325;
const fnv_prime: u64 = 0x0000_0100_0000_01B3;

/// One FNV-1a step, but over a 64-bit word instead of a byte. Every stage checksum is a chain of
/// these.
pub inline fn fold(acc: u64, value: u64) u64 {
    return (acc ^ value) *% fnv_prime;
}

pub fn fnv1a64(bytes: []const u8) u64 {
    var h = fnv_basis;
    for (bytes) |b| h = fold(h, b);
    return h;
}

pub const SplitMix64 = struct {
    state: u64,

    pub fn next(r: *SplitMix64) u64 {
        r.state +%= 0x9E37_79B9_7F4A_7C15;
        var z = r.state;
        z = (z ^ (z >> 30)) *% 0xBF58_476D_1CE4_E5B9;
        z = (z ^ (z >> 27)) *% 0x94D0_49BB_1331_11EB;
        return z ^ (z >> 31);
    }
};

pub const TickerMsg = extern struct {
    update_id: u64 = 0,
    ts_ms: u64 = 0,
    bid_px: i64 = 0,
    bid_qty: i64 = 0,
    ask_px: i64 = 0,
    ask_qty: i64 = 0,
    symbol_id: u16 = 0,

    pub inline fn foldInto(m: TickerMsg, start: u64) u64 {
        var acc = fold(start, m.update_id);
        acc = fold(acc, m.symbol_id);
        acc = fold(acc, @bitCast(m.bid_px));
        acc = fold(acc, @bitCast(m.bid_qty));
        acc = fold(acc, @bitCast(m.ask_px));
        acc = fold(acc, @bitCast(m.ask_qty));
        return fold(acc, m.ts_ms);
    }
};
comptime {
    std.debug.assert(@sizeOf(TickerMsg) == 56);
}

/// One frame without its newline. Only `PaddedStream` creates it, which guarantees that
/// `ptr - 1 .. ptr + parse_window` is readable whatever the frame contains.
pub const Frame = extern struct {
    ptr: [*]const u8,
    len: usize,

    pub inline fn text(f: Frame) []const u8 {
        return f.ptr[0..f.len];
    }
};

/// Newline-terminated frames between `pad_front` and `parse_window` zero bytes.
pub const PaddedStream = struct {
    buf: []u8,

    /// Copies `data` between the pads. A missing newline at the end is added, so a stream that is
    /// not empty always ends with a complete frame.
    pub fn init(gpa: Allocator, data: []const u8) Allocator.Error!PaddedStream {
        const complete = data.len == 0 or data[data.len - 1] == '\n';
        const newline = if (complete) "" else "\n";
        const front: [pad_front]u8 = @splat(0);
        const window: [parse_window]u8 = @splat(0);
        return .{ .buf = try std.mem.concat(gpa, u8, &.{ &front, data, newline, &window }) };
    }

    pub fn deinit(s: PaddedStream, gpa: Allocator) void {
        gpa.free(s.buf);
    }

    pub inline fn bytes(s: *const PaddedStream) []const u8 {
        return s.buf[pad_front .. s.buf.len - parse_window];
    }

    /// `start <= end <= s.bytes().len`.
    pub inline fn frame(s: *const PaddedStream, start: usize, end: usize) Frame {
        return .{ .ptr = s.bytes().ptr + start, .len = end - start };
    }
};

/// Writes `value` with exactly 8 decimals, or in its shortest form.
pub fn formatFixed9(buf: *[32]u8, value: u64, shortest: bool) []const u8 {
    const whole = value / fixed9_scale;
    const frac = value % fixed9_scale;
    if (!shortest) return std.fmt.bufPrint(buf, "{d}.{d:0>8}", .{ whole, frac / 10 }) catch unreachable;
    const text = std.fmt.bufPrint(buf, "{d}.{d:0>9}", .{ whole, frac }) catch unreachable;
    return std.mem.trimEnd(u8, std.mem.trimEnd(u8, text, "0"), ".");
}

/// Deterministic book-ticker feed. Every 16th frame prints its decimals in shortest form.
pub fn generateSyntheticStream(gpa: Allocator, n_msgs: usize) Allocator.Error!PaddedStream {
    var rng: SplitMix64 = .{ .state = seed };
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    for (0..n_msgs) |i| {
        const sym = rng.next() & 0x0F;
        const base = 100 + sym * 4_200 + rng.next() % 500;
        var bid = base * fixed9_scale + rng.next() % 100_000_000 * 10;
        const spread = 1 + rng.next() % 25;
        var qty: [2]u64 = undefined;
        for (&qty) |*q| {
            q.* = rng.next() % 50 * fixed9_scale;
            q.* += (1 + rng.next() % 99_999_999) * 10;
        }
        var tick: u64 = 1_000_000;
        const shortest = i % 16 == 15;
        if (shortest) {
            const r = rng.next();
            const step = pow10[r % 9];
            const ninth = (r >> 32) % 10;
            bid = (bid + ninth) / step * step;
            for (&qty) |*q| q.* = @max((q.* + ninth) / step * step, step);
            tick = @max(tick, step);
        }
        var text: [4][32]u8 = undefined;
        try out.print(
            gpa,
            "{{\"u\":{d},\"s\":\"SYM{d:0>2}\",\"b\":\"{s}\",\"B\":\"{s}\",\"a\":\"{s}\",\"A\":\"{s}\",\"T\":{d}}}\n",
            .{
                10_000_000 + i,
                sym,
                formatFixed9(&text[0], bid, shortest),
                formatFixed9(&text[1], qty[0], shortest),
                formatFixed9(&text[2], bid + spread * tick, shortest),
                formatFixed9(&text[3], qty[1], shortest),
                1_700_000_000_000 + i * 3,
            },
        );
    }
    return .init(gpa, out.items);
}

const ascii_zeros: u64 = 0x3030_3030_3030_3030;

inline fn load8(p: [*]const u8) u64 {
    return @bitCast(p[0..8].*);
}

/// Zero when all eight bytes are ASCII digits.
inline fn nonDigits(w: u64) u64 {
    return ((w -% ascii_zeros) | (w +% 0x4646_4646_4646_4646)) & 0x8080_8080_8080_8080;
}

/// Eight ASCII digits, first digit in the lowest byte, folded by three multiply-shift steps.
inline fn swar8(word8: u64) u64 {
    var w = (word8 & 0x0F0F_0F0F_0F0F_0F0F) *% 2_561 >> 8;
    w = (w & 0x00FF_00FF_00FF_00FF) *% 6_553_601 >> 16;
    return (w & 0x0000_FFFF_0000_FFFF) *% 42_949_672_960_001 >> 32;
}

/// The first `n` bytes of `w`, right-aligned behind ASCII zeros. `n` is `1..7`.
inline fn leadingDigits(w: u64, n: usize) u64 {
    return w << @intCast(64 - 8 * n) | ascii_zeros >> @intCast(8 * n);
}

/// 1 to 18 ASCII digits.
pub fn parseUintV1(s: []const u8) ?u64 {
    if (s.len == 0 or s.len > 18) return null;
    var value: u64 = 0;
    for (s) |b| {
        if (b < '0' or b > '9') return null;
        value = value * 10 + (b - '0');
    }
    return value;
}

/// Decimal with 1 to 9 integer digits and, after a dot, 1 to 9 fractional digits.
pub fn parseFixed9V1(s: []const u8) ?i64 {
    var dot: usize = 0;
    while (dot < s.len and s[dot] != '.') dot += 1;
    const frac = if (dot < s.len) s[dot + 1 ..] else "0";
    if (dot > 9 or frac.len > 9) return null;
    const whole = parseUintV1(s[0..dot]) orelse return null;
    const part = parseUintV1(frac) orelse return null;
    return @intCast(whole * fixed9_scale + part * pow10[9 - frac.len]);
}

noinline fn scalarUint(s: []const u8) ?u64 {
    @branchHint(.cold);
    return parseUintV1(s);
}

noinline fn scalarFixed9(s: []const u8) ?i64 {
    @branchHint(.cold);
    return parseFixed9V1(s);
}

noinline fn scalarTicker(f: Frame) ?TickerMsg {
    @branchHint(.cold);
    return parseTickerV1(f);
}

/// SWAR for 8 to 15 digits, scalar otherwise.
inline fn parseUintV2(s: []const u8) ?u64 {
    const n = s.len -% 8;
    if (n > 7) return scalarUint(s);
    const hi = if (n == 0) ascii_zeros else leadingDigits(load8(s.ptr), n);
    const lo = load8(s.ptr + n);
    if (nonDigits(hi) | nonDigits(lo) != 0) return null;
    return swar8(hi) * 100_000_000 + swar8(lo);
}

/// SWAR for 8 fractional and 1 to 7 integer digits, scalar for every other shape.
pub inline fn parseFixed9V2(s: []const u8) ?i64 {
    const n = s.len -% 9;
    if (n -% 1 < 7 and s[n] == '.') {
        const whole = leadingDigits(load8(s.ptr), n);
        const frac = load8(s.ptr + n + 1);
        if (nonDigits(whole) | nonDigits(frac) == 0) {
            return @intCast(swar8(whole) * fixed9_scale + swar8(frac) * 10);
        }
    }
    return scalarFixed9(s);
}

fn parseSymbol(s: []const u8) ?u16 {
    if (s.len != 5 or s[0] != 'S' or s[1] != 'Y' or s[2] != 'M') return null;
    const id = parseUintV1(s[3..]) orelse return null;
    return if (id < num_symbols) @intCast(id) else null;
}

/// A distinct bit for each of the seven keys.
inline fn keyBit(key: u8) u64 {
    return @as(u64, 1) << @intCast(key & 63);
}

const all_keys: u64 = bits: {
    var all: u64 = 0;
    for ("usbBaAT") |key| all |= keyBit(key);
    break :bits all;
};

/// Scalar key-value scan. Accepts the seven keys in any order, each exactly once.
pub fn parseTickerV1(frame: Frame) ?TickerMsg {
    const f = frame.text();
    if (f.len == 0 or f[0] != '{') return null;
    var m: TickerMsg = .{};
    var seen: u64 = 0;
    var at: usize = 1;
    while (true) {
        if (f.len - at < 5 or f[at] != '"' or f[at + 2] != '"' or f[at + 3] != ':') return null;
        const key = f[at + 1];
        const quoted = f[at + 4] == '"';
        const start = at + 4 + @intFromBool(quoted);
        var end = start;
        while (end < f.len and (if (quoted) f[end] != '"' else f[end] != ',' and f[end] != '}')) end += 1;
        const after = end + @intFromBool(quoted);
        if (after >= f.len) return null;

        const text = f[start..end];
        if (quoted != switch (key) {
            's', 'b', 'B', 'a', 'A' => true,
            else => false,
        }) return null;
        switch (key) {
            'u' => m.update_id = parseUintV1(text) orelse return null,
            's' => m.symbol_id = parseSymbol(text) orelse return null,
            'b' => m.bid_px = parseFixed9V1(text) orelse return null,
            'B' => m.bid_qty = parseFixed9V1(text) orelse return null,
            'a' => m.ask_px = parseFixed9V1(text) orelse return null,
            'A' => m.ask_qty = parseFixed9V1(text) orelse return null,
            'T' => m.ts_ms = parseUintV1(text) orelse return null,
            else => return null,
        }
        if (seen & keyBit(key) != 0) return null;
        seen |= keyBit(key);
        switch (f[after]) {
            ',' => at = after + 1,
            '}' => return if (after + 1 == f.len and seen == all_keys) m else null,
            else => return null,
        }
    }
}

/// `text` as a little-endian word, zero-extended.
fn word(comptime text: []const u8) u64 {
    var bytes: [8]u8 = @splat(0);
    @memcpy(bytes[0..text.len], text);
    return @bitCast(bytes);
}

/// Text that must follow each quoted number.
const separators = [4][]const u8{ "\",\"B\":\"", "\",\"a\":\"", "\",\"A\":\"", "\",\"T\":" };

/// The expected key order only. `null` means "ask the scalar parser", not "invalid".
pub inline fn parseTickerFast(frame: Frame) ?TickerMsg {
    const p = frame.ptr;
    var quotes: simd.QuoteIter = .init(p);

    // `{"u":<digits>,"s":"SYMdd","b":"` where the third quote opens the `s` key.
    // Offsets never exceed 128 + 16, so every load ends inside `parse_window`.
    var diff = (load8(p) ^ comptime word("{\"u\":")) << 24;
    quotes.skip(2);
    const comma = quotes.next() - 1;
    diff |= load8(p + comma) ^ comptime word(",\"s\":\"SY");
    const tail = load8(p + comma + 8);
    diff |= (tail ^ comptime word("M00\",\"b\"")) & ~@as(u64, 0x00FF_FF00);
    diff |= (load8(p + comma + 16) ^ comptime word(":\"")) << 48;
    const tens = (tail >> 8 & 0xFF) -% '0';
    const ones = (tail >> 16 & 0xFF) -% '0';
    const symbol_id = tens *% 10 +% ones;
    diff |= @intFromBool(tens > 1) | @intFromBool(ones > 9) | @intFromBool(symbol_id >= num_symbols);

    // Four quoted numbers; each closing quote starts a known separator.
    quotes.skip(6);
    var open = comma + 18;
    var span: [4][2]usize = undefined;
    inline for (separators, &span) |text, *s| {
        const close = quotes.next();
        quotes.skip(3);
        diff |= (load8(p + close) ^ comptime word(text)) << (64 - 8 * text.len);
        s.* = .{ open, close };
        open = close + text.len;
    }

    // `<digits>}` up to the end of the frame. A last quote at 128 means "not found".
    const ts_len = frame.len -% (open + 1);
    diff |= @intFromBool(span[3][1] >= 128) | @intFromBool(ts_len > 18);
    diff |= (p + frame.len - 1)[0] ^ '}';
    if (diff != 0) return null;

    // The last quote is real, so all quotes before it are. Every separator matched, so the spans
    // are ordered, do not overlap and end below 128.
    return .{
        .update_id = parseUintV2(p[5..comma]) orelse return null,
        .ts_ms = parseUintV2(p[open..][0..ts_len]) orelse return null,
        .bid_px = parseFixed9V2(p[span[0][0]..span[0][1]]) orelse return null,
        .bid_qty = parseFixed9V2(p[span[1][0]..span[1][1]]) orelse return null,
        .ask_px = parseFixed9V2(p[span[2][0]..span[2][1]]) orelse return null,
        .ask_qty = parseFixed9V2(p[span[3][0]..span[3][1]]) orelse return null,
        .symbol_id = @intCast(symbol_id),
    };
}

/// SIMD quote mask, one schema branch and SWAR numbers. Same results as `parseTickerV1`.
pub inline fn parseTickerV2(frame: Frame) ?TickerMsg {
    return parseTickerFast(frame) orelse scalarTicker(frame);
}
