//! Synthetic feed generator, 64-byte SIMD masks, and the scalar (`v1`) and SIMD/SWAR (`v2`) parsers.

use core::marker::PhantomData;
use std::io::Write;

/// Zero bytes in front of the stream, so the byte before any frame is readable.
pub const PAD_FRONT: usize = 64;
/// Bytes readable from every frame start: two 64-byte blocks plus slack for word loads.
pub const PARSE_WINDOW: usize = 192;
pub const NUM_SYMBOLS: usize = 16;
pub const FIXED9_SCALE: i64 = 1_000_000_000;
pub const SEED: u64 = 0x524F_5345_5454_4131;
/// Folded instead of a message when a frame is rejected.
pub const REJECTED: u64 = u64::MAX;

const POW10: [i64; 10] = {
    let mut t = [1; 10];
    let mut i = 1;
    while i < 10 {
        t[i] = t[i - 1] * 10;
        i += 1;
    }
    t
};

pub const FNV_BASIS: u64 = 0xCBF2_9CE4_8422_2325;
const FNV_PRIME: u64 = 0x0000_0100_0000_01B3;

/// One FNV-1a step, but over a 64-bit word instead of a byte. Every stage checksum is a chain
/// of these.
#[inline(always)]
pub const fn fold(acc: u64, value: u64) -> u64 {
    (acc ^ value).wrapping_mul(FNV_PRIME)
}

pub fn fnv1a_64(bytes: &[u8]) -> u64 {
    bytes.iter().fold(FNV_BASIS, |h, &b| fold(h, b as u64))
}

pub struct SplitMix64(pub u64);

impl SplitMix64 {
    pub fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct TickerMsg {
    pub update_id: u64,
    pub ts_ms: u64,
    pub bid_px: i64,
    pub bid_qty: i64,
    pub ask_px: i64,
    pub ask_qty: i64,
    pub symbol_id: u16,
}
const _: () = assert!(size_of::<TickerMsg>() == 56);

impl TickerMsg {
    #[inline(always)]
    pub fn fold_into(&self, mut acc: u64) -> u64 {
        acc = fold(acc, self.update_id);
        acc = fold(acc, self.symbol_id as u64);
        acc = fold(acc, self.bid_px as u64);
        acc = fold(acc, self.bid_qty as u64);
        acc = fold(acc, self.ask_px as u64);
        acc = fold(acc, self.ask_qty as u64);
        fold(acc, self.ts_ms)
    }
}

/// Newline-terminated frames between `PAD_FRONT` and `PARSE_WINDOW` zero bytes.
pub struct PaddedStream {
    buf: Vec<u8>,
}

impl PaddedStream {
    /// Copies `bytes` between the pads. A missing newline at the end is added, so a stream
    /// that is not empty always ends with a complete frame.
    pub fn new(bytes: &[u8]) -> Self {
        let complete = bytes.is_empty() || bytes.ends_with(b"\n");
        let newline: &[u8] = if complete { b"" } else { b"\n" };
        let (front, window) = ([0; PAD_FRONT], [0; PARSE_WINDOW]);
        Self {
            buf: [&front[..], bytes, newline, &window[..]].concat(),
        }
    }

    #[inline(always)]
    pub fn bytes(&self) -> &[u8] {
        // SAFETY: `new` allocates both pads around the stream.
        unsafe {
            self.buf
                .get_unchecked(PAD_FRONT..self.buf.len() - PARSE_WINDOW)
        }
    }

    /// Address of stream offset `pos`. It is derived from the whole buffer and not from
    /// `bytes()`, because the parsers also read the pads through it.
    #[inline(always)]
    pub fn window(&self, pos: usize) -> *const u8 {
        self.buf.as_ptr().wrapping_add(PAD_FRONT + pos)
    }

    /// # Safety
    /// `start <= end <= self.bytes().len()`.
    #[inline(always)]
    pub unsafe fn frame(&self, start: usize, end: usize) -> Frame<'_> {
        debug_assert!(start <= end && end <= self.bytes().len());
        Frame {
            ptr: self.window(start),
            len: end - start,
            _stream: PhantomData,
        }
    }
}

/// One frame without its newline. Only `PaddedStream` creates it, which guarantees that
/// `ptr - 1 .. ptr + PARSE_WINDOW` is readable whatever the frame contains.
#[derive(Clone, Copy)]
pub struct Frame<'a> {
    ptr: *const u8,
    len: usize,
    _stream: PhantomData<&'a [u8]>,
}

impl<'a> Frame<'a> {
    #[inline(always)]
    pub fn bytes(self) -> &'a [u8] {
        // SAFETY: a frame lies inside its stream.
        unsafe { core::slice::from_raw_parts(self.ptr, self.len) }
    }
}

/// `value` with exactly 8 decimals, or in its shortest form.
pub fn format_fixed9(value: u64, shortest: bool) -> String {
    let (int, frac) = (value / 1_000_000_000, value % 1_000_000_000);
    if !shortest {
        return format!("{int}.{:08}", frac / 10);
    }
    let text = format!("{int}.{frac:09}");
    text.trim_end_matches('0').trim_end_matches('.').to_owned()
}

/// Deterministic book-ticker feed. Every 16th frame prints its decimals in shortest form.
pub fn generate_synthetic_stream(n_msgs: usize) -> PaddedStream {
    let mut rng = SplitMix64(SEED);
    let mut out = Vec::with_capacity(n_msgs * 128);
    for i in 0..n_msgs as u64 {
        let sym = rng.next() & 0x0F;
        let base = 100 + sym * 4_200 + rng.next() % 500;
        let mut bid = base * 1_000_000_000 + rng.next() % 100_000_000 * 10;
        let spread = 1 + rng.next() % 25;
        let mut qty = [0u64; 2];
        for q in &mut qty {
            let int = rng.next() % 50;
            *q = int * 1_000_000_000 + (1 + rng.next() % 99_999_999) * 10;
        }
        let mut tick = 1_000_000;
        let shortest = i % 16 == 15;
        if shortest {
            let r = rng.next();
            let step = POW10[(r % 9) as usize] as u64;
            let ninth = (r >> 32) % 10;
            bid = (bid + ninth) / step * step;
            qty = qty.map(|q| ((q + ninth) / step * step).max(step));
            tick = tick.max(step);
        }
        writeln!(
            out,
            r#"{{"u":{},"s":"SYM{sym:02}","b":"{}","B":"{}","a":"{}","A":"{}","T":{}}}"#,
            10_000_000 + i,
            format_fixed9(bid, shortest),
            format_fixed9(qty[0], shortest),
            format_fixed9(bid + spread * tick, shortest),
            format_fixed9(qty[1], shortest),
            1_700_000_000_000 + i * 3,
        )
        .expect("writing to a Vec cannot fail");
    }
    PaddedStream::new(&out)
}

/// Bit `i` of the result is set when byte `i` of the block equals `needle`.
///
/// # Safety
/// `p..p + 64` is readable.
#[cfg(target_arch = "aarch64")]
#[inline(always)]
pub unsafe fn eq_mask_64(p: *const u8, needle: u8) -> u64 {
    use core::arch::aarch64::*;
    const WEIGHTS: [u8; 16] = [1, 2, 4, 8, 16, 32, 64, 128, 1, 2, 4, 8, 16, 32, 64, 128];
    // The masked lanes share no bits, so LLVM turns the add inside `vpaddq_u8` into an `or`
    // and then needs three instructions for it. The `asm!` keeps the single `addp`.
    let addp = |a: uint8x16_t, b: uint8x16_t| {
        let sum: uint8x16_t;
        // SAFETY: one register-only NEON instruction.
        unsafe {
            core::arch::asm!(
                "addp {0:v}.16b, {1:v}.16b, {2:v}.16b",
                out(vreg) sum, in(vreg) a, in(vreg) b,
                options(pure, nomem, nostack, preserves_flags)
            );
        }
        sum
    };
    // SAFETY: NEON is part of the aarch64 baseline; the caller guarantees the 64 bytes.
    unsafe {
        let (n, w) = (vdupq_n_u8(needle), vld1q_u8(WEIGHTS.as_ptr()));
        let a = vandq_u8(vceqq_u8(vld1q_u8(p), n), w);
        let b = vandq_u8(vceqq_u8(vld1q_u8(p.add(16)), n), w);
        let c = vandq_u8(vceqq_u8(vld1q_u8(p.add(32)), n), w);
        let d = vandq_u8(vceqq_u8(vld1q_u8(p.add(48)), n), w);
        let abcd = addp(addp(a, b), addp(c, d));
        vgetq_lane_u64::<0>(vreinterpretq_u64_u8(addp(abcd, abcd)))
    }
}

/// Bit `i` of the result is set when byte `i` of the block equals `needle`.
///
/// # Safety
/// `p..p + 64` is readable.
#[cfg(all(target_arch = "x86_64", target_feature = "avx2"))]
#[inline(always)]
pub unsafe fn eq_mask_64(p: *const u8, needle: u8) -> u64 {
    use core::arch::x86_64::*;
    // SAFETY: AVX2 is enabled for this build; the caller guarantees the 64 bytes.
    unsafe {
        let n = _mm256_set1_epi8(needle as i8);
        let lo = _mm256_cmpeq_epi8(_mm256_loadu_si256(p.cast()), n);
        let hi = _mm256_cmpeq_epi8(_mm256_loadu_si256(p.add(32).cast()), n);
        let lo = _mm256_movemask_epi8(lo) as u32 as u64;
        lo | (_mm256_movemask_epi8(hi) as u32 as u64) << 32
    }
}

/// Bit `i` of the result is set when byte `i` of the block equals `needle`.
///
/// # Safety
/// `p..p + 64` is readable.
#[cfg(not(any(
    target_arch = "aarch64",
    all(target_arch = "x86_64", target_feature = "avx2")
)))]
#[inline(always)]
pub unsafe fn eq_mask_64(p: *const u8, needle: u8) -> u64 {
    // SAFETY: the caller guarantees the 64 bytes.
    eq_mask_64_scalar(unsafe { &*p.cast() }, needle)
}

/// Portable reference for the SIMD versions.
pub fn eq_mask_64_scalar(block: &[u8; 64], needle: u8) -> u64 {
    let bit = |m, (i, &b)| m | ((b == needle) as u64) << i;
    block.iter().enumerate().fold(0, bit)
}

/// Quote positions in the first 128 bytes of a frame, in order, then 128 forever.
struct QuoteIter {
    w: u128,
}

impl QuoteIter {
    #[inline(always)]
    fn new(frame: Frame<'_>) -> Self {
        // SAFETY: `PARSE_WINDOW` bytes are readable from every frame start.
        let (lo, hi) = unsafe {
            (
                eq_mask_64(frame.ptr, b'"'),
                eq_mask_64(frame.ptr.add(64), b'"'),
            )
        };
        Self {
            w: lo as u128 | (hi as u128) << 64,
        }
    }

    #[inline(always)]
    fn next(&mut self) -> usize {
        let at = self.w.trailing_zeros() as usize;
        self.w &= self.w.wrapping_sub(1);
        at
    }

    #[inline(always)]
    fn skip<const N: usize>(&mut self) {
        for _ in 0..N {
            self.w &= self.w.wrapping_sub(1);
        }
    }
}

const ASCII_ZEROS: u64 = 0x3030_3030_3030_3030;

/// Zero when all eight bytes are ASCII digits.
#[inline(always)]
const fn non_digits(w: u64) -> u64 {
    (w.wrapping_sub(ASCII_ZEROS) | w.wrapping_add(0x4646_4646_4646_4646)) & 0x8080_8080_8080_8080
}

/// Eight ASCII digits, first digit in the lowest byte, folded by three multiply-shift steps.
#[inline(always)]
const fn swar8(w: u64) -> u64 {
    let w = (w & 0x0F0F_0F0F_0F0F_0F0F).wrapping_mul(2_561) >> 8;
    let w = (w & 0x00FF_00FF_00FF_00FF).wrapping_mul(6_553_601) >> 16;
    (w & 0x0000_FFFF_0000_FFFF).wrapping_mul(42_949_672_960_001) >> 32
}

#[inline(always)]
fn load8(s: &[u8], at: usize) -> u64 {
    let mut word = [0; 8];
    word.copy_from_slice(&s[at..at + 8]);
    u64::from_le_bytes(word)
}

/// The first `n` bytes of `w`, right-aligned behind ASCII zeros. `n` is `1..=7`.
#[inline(always)]
const fn leading_digits(w: u64, n: usize) -> u64 {
    w << (64 - 8 * n) | ASCII_ZEROS >> (8 * n)
}

/// 1 to 18 ASCII digits.
#[inline]
fn parse_uint_v1(s: &[u8]) -> Option<u64> {
    if s.is_empty() || s.len() > 18 {
        return None;
    }
    s.iter().try_fold(0, |v, &b| {
        b.is_ascii_digit().then(|| v * 10 + (b - b'0') as u64)
    })
}

/// SWAR for 8 to 15 digits, scalar otherwise.
#[inline(always)]
fn parse_uint_v2(s: &[u8]) -> Option<u64> {
    let (hi, lo) = match s.len() {
        8 => (ASCII_ZEROS, load8(s, 0)),
        n @ 9..=15 => (leading_digits(load8(s, 0), n - 8), load8(s, n - 8)),
        _ => return scalar_uint(s),
    };
    (non_digits(hi) | non_digits(lo) == 0).then(|| swar8(hi) * 100_000_000 + swar8(lo))
}

/// Decimal with 1 to 9 integer digits and, after a dot, 1 to 9 fractional digits.
#[inline]
pub fn parse_fixed9_v1(s: &[u8]) -> Option<i64> {
    let dot = s.iter().position(|&b| b == b'.');
    let (int, frac) = match dot {
        Some(at) => (&s[..at], &s[at + 1..]),
        None => (s, &b"0"[..]),
    };
    if int.len() > 9 || frac.len() > 9 {
        return None;
    }
    let int = parse_uint_v1(int)? as i64;
    Some(int * FIXED9_SCALE + parse_uint_v1(frac)? as i64 * POW10[9 - frac.len()])
}

/// SWAR for 8 fractional and 1 to 7 integer digits, scalar for every other shape.
#[inline(always)]
pub fn parse_fixed9_v2(s: &[u8]) -> Option<i64> {
    let n = s.len().wrapping_sub(9);
    if (1..=7).contains(&n) && s[n] == b'.' {
        let int = leading_digits(load8(s, 0), n);
        let frac = load8(s, n + 1);
        if non_digits(int) | non_digits(frac) == 0 {
            return Some(swar8(int) as i64 * FIXED9_SCALE + swar8(frac) as i64 * 10);
        }
    }
    scalar_fixed9(s)
}

#[cold]
#[inline(never)]
fn scalar_uint(s: &[u8]) -> Option<u64> {
    parse_uint_v1(s)
}

#[cold]
#[inline(never)]
fn scalar_fixed9(s: &[u8]) -> Option<i64> {
    parse_fixed9_v1(s)
}

#[cold]
#[inline(never)]
fn scalar_ticker(frame: Frame<'_>) -> Option<TickerMsg> {
    parse_ticker_v1(frame)
}

#[inline]
fn parse_symbol(s: &[u8]) -> Option<u16> {
    let &[b'S', b'Y', b'M', tens @ b'0'..=b'9', ones @ b'0'..=b'9'] = s else {
        return None;
    };
    let id = (tens - b'0') as u16 * 10 + (ones - b'0') as u16;
    ((id as usize) < NUM_SYMBOLS).then_some(id)
}

/// A distinct bit for each of the seven keys.
const fn key_bit(key: u8) -> u64 {
    1 << (key & 63)
}

const ALL_KEYS: u64 = {
    let (mut all, mut i) = (0, 0);
    while i < 7 {
        all |= key_bit(b"usbBaAT"[i]);
        i += 1;
    }
    all
};

/// Scalar key-value scan. Accepts the seven keys in any order, each exactly once.
#[inline]
pub fn parse_ticker_v1(frame: Frame<'_>) -> Option<TickerMsg> {
    let mut rest = frame.bytes().strip_prefix(b"{")?;
    let mut m = TickerMsg::default();
    let mut seen = 0;
    loop {
        let &[b'"', key, b'"', b':', ref value @ ..] = rest else {
            return None;
        };
        let quoted = value.first() == Some(&b'"');
        let value = &value[quoted as usize..];
        let end = value.iter().position(|&b| match quoted {
            true => b == b'"',
            false => b == b',' || b == b'}',
        })?;
        let text = &value[..end];
        match (key, quoted) {
            (b'u', false) => m.update_id = parse_uint_v1(text)?,
            (b's', true) => m.symbol_id = parse_symbol(text)?,
            (b'b', true) => m.bid_px = parse_fixed9_v1(text)?,
            (b'B', true) => m.bid_qty = parse_fixed9_v1(text)?,
            (b'a', true) => m.ask_px = parse_fixed9_v1(text)?,
            (b'A', true) => m.ask_qty = parse_fixed9_v1(text)?,
            (b'T', false) => m.ts_ms = parse_uint_v1(text)?,
            _ => return None,
        }
        let bit = key_bit(key);
        if seen & bit != 0 {
            return None;
        }
        seen |= bit;
        match value[end + quoted as usize..] {
            [b',', ref tail @ ..] => rest = tail,
            [b'}'] => return (seen == ALL_KEYS).then_some(m),
            _ => return None,
        }
    }
}

/// `text` as a little-endian word, zero-extended.
const fn word(text: &[u8]) -> u64 {
    let (mut w, mut i) = (0, 0);
    while i < text.len() {
        w |= (text[i] as u64) << (8 * i);
        i += 1;
    }
    w
}

/// Text that must follow each quoted number, with the length of the text.
const SEPARATORS: [(u64, usize); 4] = [
    (word(b"\",\"B\":\""), 7),
    (word(b"\",\"a\":\""), 7),
    (word(b"\",\"A\":\""), 7),
    (word(b"\",\"T\":"), 6),
];

/// The expected key order only. `None` means "ask the scalar parser", not "invalid".
#[inline(always)]
pub fn parse_ticker_fast(frame: Frame<'_>) -> Option<TickerMsg> {
    let p = frame.ptr;
    // SAFETY: `at` never exceeds 128 + 16, so the load ends inside `PARSE_WINDOW`.
    let load = |at: usize| u64::from_le(unsafe { p.add(at).cast::<u64>().read_unaligned() });
    let mut quotes = QuoteIter::new(frame);

    // `{"u":<digits>,"s":"SYMdd","b":"` where the third quote opens the `s` key.
    let mut diff = (load(0) ^ word(b"{\"u\":")) << 24;
    quotes.skip::<2>();
    let comma = quotes.next() - 1;
    diff |= load(comma) ^ word(b",\"s\":\"SY");
    let tail = load(comma + 8);
    diff |= (tail ^ word(b"M00\",\"b\"")) & !0x00FF_FF00;
    diff |= (load(comma + 16) ^ word(b":\"")) << 48;
    let tens = (tail >> 8 & 0xFF).wrapping_sub(b'0' as u64);
    let ones = (tail >> 16 & 0xFF).wrapping_sub(b'0' as u64);
    let symbol_id = tens.wrapping_mul(10).wrapping_add(ones);
    diff |= (tens > 1 || ones > 9 || symbol_id >= NUM_SYMBOLS as u64) as u64;

    // Four quoted numbers; each closing quote starts a known separator.
    quotes.skip::<6>();
    let mut open = comma + 18;
    let mut span = [(0, 0); 4];
    for (i, (text, len)) in SEPARATORS.into_iter().enumerate() {
        let close = quotes.next();
        quotes.skip::<3>();
        diff |= (load(close) ^ text) << (64 - 8 * len);
        span[i] = (open, close);
        open = close + len;
    }

    // `<digits>}` up to the end of the frame. A last quote at 128 means "not found".
    let ts_len = frame.len.wrapping_sub(open + 1);
    diff |= (span[3].1 >= 128 || ts_len > 18) as u64;
    // SAFETY: the byte before a frame and every byte of a frame are readable.
    diff |= unsafe { *p.add(frame.len).sub(1) ^ b'}' } as u64;
    if diff != 0 {
        return None;
    }

    // SAFETY: the last quote is real, so all quotes before it are. Every separator matched,
    // so spans are ordered, do not overlap and end below 128 (`ts`: below `frame.len`).
    let text = |from: usize, to: usize| unsafe {
        debug_assert!(from <= to);
        core::slice::from_raw_parts(p.add(from), to - from)
    };
    Some(TickerMsg {
        update_id: parse_uint_v2(text(5, comma))?,
        ts_ms: parse_uint_v2(text(open, open + ts_len))?,
        bid_px: parse_fixed9_v2(text(span[0].0, span[0].1))?,
        bid_qty: parse_fixed9_v2(text(span[1].0, span[1].1))?,
        ask_px: parse_fixed9_v2(text(span[2].0, span[2].1))?,
        ask_qty: parse_fixed9_v2(text(span[3].0, span[3].1))?,
        symbol_id: symbol_id as u16,
    })
}

/// SIMD quote mask, one schema branch and SWAR numbers. Same results as `parse_ticker_v1`.
#[inline(always)]
pub fn parse_ticker_v2(frame: Frame<'_>) -> Option<TickerMsg> {
    parse_ticker_fast(frame).or_else(|| scalar_ticker(frame))
}
