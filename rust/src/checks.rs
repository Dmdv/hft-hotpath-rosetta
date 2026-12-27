//! Self-checks of all modules, and the functions that `scripts/check-asm.sh` disassembles.
//!
//! The three languages run the same list of checks, so their counts must be equal.

use core::hint::{black_box, spin_loop};
use std::rc::Rc;

use crate::book_ring::{
    BookEvent, FlatBook, LEVELS, NO_ASK, NO_BID, Producer, SpscRing, compute_microprice,
    microprice_i128,
};
use crate::containers::{FixedHive, InplaceVec};
use crate::simd_parser::{
    FNV_BASIS, PaddedStream, REJECTED, SEED, SplitMix64, TickerMsg, eq_mask_64, eq_mask_64_scalar,
    fnv1a_64, fold, format_fixed9, parse_fixed9_v1, parse_fixed9_v2, parse_ticker_fast,
    parse_ticker_v1, parse_ticker_v2,
};
use crate::simd_parser::{Frame, generate_synthetic_stream};

/// Counts checks and reports the ones that fail.
#[derive(Default)]
pub struct Checks {
    pub passed: u32,
    pub failed: u32,
}

impl Checks {
    pub fn check(&mut self, ok: bool, what: &str) {
        if ok {
            self.passed += 1;
        } else {
            self.failed += 1;
            eprintln!("FAIL {what}");
        }
    }
}

// Probes. `check-asm.sh` lists every call they make. None may leave the documented fallbacks.

#[unsafe(no_mangle)]
#[inline(never)]
#[optimize(speed)]
pub fn probe_inplace_vec_init(out: &mut u64) -> usize {
    let mut v = InplaceVec::<u64, 512>::new();
    let _ = v.push(*out);
    black_box(&mut v);
    *out = v.as_slice().iter().sum();
    v.len()
}

#[unsafe(no_mangle)]
#[inline(never)]
#[optimize(speed)]
pub fn probe_parse_fixed9_v2(s: &[u8]) -> Option<i64> {
    parse_fixed9_v2(s)
}

#[unsafe(no_mangle)]
#[inline(never)]
#[optimize(speed)]
pub fn probe_parse_ticker_v2(frame: Frame<'_>) -> Option<TickerMsg> {
    parse_ticker_v2(frame)
}

#[unsafe(no_mangle)]
#[inline(never)]
#[optimize(speed)]
pub fn probe_book_apply(book: &mut FlatBook, m: &TickerMsg) {
    book.apply(m);
}

#[unsafe(no_mangle)]
#[inline(never)]
#[optimize(speed)]
pub fn probe_ring_push(tx: &mut Producer<'_, 65_536>, event: &BookEvent) -> bool {
    tx.try_push(*event)
}

// Controls. `check-asm.sh` must reject each of them, which proves that its rules can fail.

#[unsafe(no_mangle)]
#[inline(never)]
pub fn control_zeroed_init(out: &mut u64) -> usize {
    let mut v = [0u64; 512];
    v[0] = *out;
    black_box(&mut v);
    *out = v[0];
    v.len()
}

#[unsafe(no_mangle)]
#[inline(never)]
pub fn control_heap_allocation(n: usize) -> usize {
    let mut v = Vec::<u64>::with_capacity(n);
    black_box(&mut v).push(1);
    v.len()
}

#[unsafe(no_mangle)]
#[inline(never)]
pub fn control_indirect_call(f: fn(usize) -> usize, n: usize) -> usize {
    f(n) + 1
}

/// Only in Rust: the other two languages have no bounds checks in release code.
#[unsafe(no_mangle)]
#[inline(never)]
pub fn control_bounds_check(s: &[u8], at: usize) -> u8 {
    s[at]
}

pub fn containers(c: &mut Checks) {
    let mut v = InplaceVec::<u32, 4>::new();
    c.check(v.pop().is_none(), "inplace_vec: pop on empty fails");
    for i in 0..4 {
        c.check(v.push(i).is_ok(), "inplace_vec: push below capacity");
    }
    c.check(v.push(9) == Err(9), "inplace_vec: push at capacity fails");
    c.check(v.as_slice() == [0, 1, 2, 3], "inplace_vec: contents");
    c.check(v.pop() == Some(3) && v.len() == 3, "inplace_vec: pop");
    c.check(v.push(7).is_ok(), "inplace_vec: push after pop");
    c.check(v.as_slice() == [0, 1, 2, 7], "inplace_vec: slot reuse");
    v.clear();
    c.check(v.as_slice().is_empty(), "inplace_vec: clear");

    let mut h = FixedHive::<u64, 64>::new();
    for i in 0..64 {
        c.check(h.insert(100 + i) == Ok(i as usize), "hive: fill in order");
    }
    c.check(h.insert(1) == Err(1), "hive: insert when full fails");
    for slot in [41, 3, 17] {
        c.check(h.erase(slot) == Some(100 + slot as u64), "hive: erase");
        c.check(h.erase(slot).is_none(), "hive: double erase fails");
        c.check(h.get(slot).is_none(), "hive: erased slot is empty");
    }
    c.check(h.len() == 61, "hive: length after erase");
    let mut kept = (0..64).filter(|s| ![41, 3, 17].contains(s));
    let stable = kept.all(|s| h.get(s) == Some(&(100 + s as u64)));
    c.check(stable, "hive: others stay put");
    c.check(h.insert(7) == Ok(3), "hive: lowest free slot is reused");
    c.check(h.get(64).is_none(), "hive: out-of-range handle");

    let token = Rc::new(());
    {
        let mut owners = InplaceVec::<Rc<()>, 8>::new();
        let mut pool = FixedHive::<Rc<()>, 8>::new();
        for _ in 0..5 {
            let _ = owners.push(token.clone());
            let _ = pool.insert(token.clone());
        }
        drop(owners.pop());
        drop(pool.erase(2));
        let live = Rc::strong_count(&token) == 1 + 4 + 4;
        c.check(live, "containers: live elements");
    }
    let released = Rc::strong_count(&token) == 1;
    c.check(released, "containers: every element is destroyed once");

    let (mut a, mut b) = (5, 5);
    c.check(probe_inplace_vec_init(&mut a) == 1 && a == 5, "probe: init");
    c.check(
        control_zeroed_init(&mut b) == 512 && b == 5,
        "control: init",
    );
    c.check(control_heap_allocation(4) == 1, "control: allocation");
    let bounds = control_bounds_check(b"ab", black_box(1)) == b'b';
    let next = control_indirect_call(black_box(|n| n + 1), 1) == 3;
    c.check(next && bounds, "control: indirect call");
}

fn check_masks(c: &mut Checks) {
    let mut buf = [0u8; 64 + 16];
    for offset in 0..16 {
        let mut ok = true;
        for bit in 0..64 {
            buf[offset + bit] = b'"';
            // SAFETY: 64 bytes follow every offset below 16.
            ok &= unsafe { eq_mask_64(buf.as_ptr().add(offset), b'"') } == 1 << bit;
            buf[offset + bit] = 0;
        }
        c.check(ok, "eq_mask_64: single bit at every position");
    }
    let mut rng = SplitMix64(SEED);
    let mut ok = true;
    for _ in 0..1_000 {
        let block: [u8; 64] = core::array::from_fn(|_| b'"' ^ (rng.next() & 0x81) as u8);
        // SAFETY: the block is 64 bytes long.
        ok &= unsafe { eq_mask_64(block.as_ptr(), b'"') } == eq_mask_64_scalar(&block, b'"');
    }
    c.check(ok, "eq_mask_64: equals the scalar reference");
}

fn check_fixed9(c: &mut Checks) {
    #[rustfmt::skip]
    const ACCEPT: [(&str, i64); 18] = [
        ("0", 0), ("7", 7_000_000_000), ("0.00000001", 10), ("0.000000001", 1),
        ("1.5", 1_500_000_000), ("1.25", 1_250_000_000), ("1.125", 1_125_000_000),
        ("1.0625", 1_062_500_000), ("1.03125", 1_031_250_000), ("1.015625", 1_015_625_000),
        ("1.0078125", 1_007_812_500), ("1.00390625", 1_003_906_250),
        ("1.001953125", 1_001_953_125), ("67420.12500000", 67_420_125_000_000),
        ("1234567.12345678", 1_234_567_123_456_780), ("12345678.12345678", 12_345_678_123_456_780),
        ("000000001.10000000", 1_100_000_000), ("999999999.999999999", 999_999_999_999_999_999),
    ];
    const REJECT: [&[u8]; 20] = [
        b"",
        b".",
        b".5",
        b"5.",
        b"-1",
        b"+1",
        b" 1",
        b"1 ",
        b"1.2.3",
        b"1e5",
        b"1234567890",
        b"1234567890.00000000",
        b"1.0000000001",
        b"1a.00000000",
        b"12.0000000a",
        b"1/.00000000",
        b"1:.00000000",
        b"1.0000000/",
        b"1.0000000:",
        b"\xB1.00000000",
    ];
    for (text, value) in ACCEPT {
        let both = [parse_fixed9_v1, probe_parse_fixed9_v2].map(|parse| parse(text.as_bytes()));
        c.check(both == [Some(value); 2], "fixed9: accepted value");
    }
    for text in REJECT {
        let both = [parse_fixed9_v1(text), parse_fixed9_v2(text)];
        c.check(both == [None; 2], "fixed9: malformed text is rejected");
    }
    let mut rng = SplitMix64(SEED);
    let mut ok = true;
    for i in 0..20_000 {
        let value = rng.next() % 10_u64.pow(9 + i % 10);
        let text = format_fixed9(value, true);
        ok &= parse_fixed9_v1(text.as_bytes()) == Some(value as i64);
        ok &= parse_fixed9_v2(text.as_bytes()) == Some(value as i64);
        let value = value / 10 * 10;
        let text = format_fixed9(value, false);
        ok &= parse_fixed9_v1(text.as_bytes()) == Some(value as i64);
        ok &= parse_fixed9_v2(text.as_bytes()) == Some(value as i64);
    }
    c.check(ok, "fixed9: format and parse round trip");
}

/// Parses `text` with both parsers; they must agree whatever the input is.
fn parse_both(c: &mut Checks, text: &[u8]) -> Option<TickerMsg> {
    let s = PaddedStream::new(text);
    // SAFETY: the frame is the whole stream.
    let frame = unsafe { s.frame(0, text.len()) };
    let v2 = probe_parse_ticker_v2(frame);
    c.check(parse_ticker_v1(frame) == v2, "ticker: v1 and v2 agree");
    v2
}

fn check_ticker(c: &mut Checks) {
    const MEMBERS: [&str; 7] = [
        r#""u":10000001"#,
        r#""s":"SYM07""#,
        r#""b":"67420.12500000""#,
        r#""B":"1.25000000""#,
        r#""a":"67420.37500000""#,
        r#""A":"0.87500000""#,
        r#""T":1700000000001"#,
    ];
    let expected = TickerMsg {
        update_id: 10_000_001,
        ts_ms: 1_700_000_000_001,
        bid_px: 67_420_125_000_000,
        bid_qty: 1_250_000_000,
        ask_px: 67_420_375_000_000,
        ask_qty: 875_000_000,
        symbol_id: 7,
    };
    let join = |m: &[&str]| format!("{{{}}}", m.join(","));
    let good = join(&MEMBERS);
    for turn in 0..7 {
        let mut m = MEMBERS;
        m.rotate_left(turn);
        let got = parse_both(c, join(&m).as_bytes());
        c.check(got == Some(expected), "ticker: any key order");
    }
    for cut in 0..good.len() {
        // The next frame follows, so its quotes and digits are in the parse window.
        let s = PaddedStream::new(format!("{}\n{good}\n", &good[..cut]).as_bytes());
        // SAFETY: `cut` is inside the stream.
        let frame = unsafe { s.frame(0, cut) };
        let got = [parse_ticker_v1(frame), parse_ticker_v2(frame)];
        c.check(got == [None; 2], "ticker: truncated frame is rejected");
    }
    for (from, to) in [
        ("SYM07", "SYM16"),
        ("SYM07", "SYM7"),
        ("SYM07", "BTC07"),
        ("\"b\"", "\"c\""),
        ("\"B\"", "\"b\""),
        ("10000001", "\"10000001\""),
        ("10000001", ""),
        ("\"0.87500000\"", "0.87500000"),
        ("1700000000001", "1700000000001234567"),
        ("1700000000001}", "1700000000001}}"),
        (",\"T\":1700000000001", ""),
        ("}", ",\"T\":1700000000001}"),
        (",\"a\"", ", \"a\""),
        ("67420.12500000", "-7420.12500000"),
    ] {
        let got = parse_both(c, good.replacen(from, to, 1).as_bytes());
        c.check(got.is_none(), "ticker: malformed frame is rejected");
    }
    let long = good
        .replace("10000001", "123456789012345678")
        .replace("1700000000001", "123456789012345678")
        .replace("1.25000000", "123456789.123456789");
    let expected = TickerMsg {
        update_id: 123_456_789_012_345_678,
        ts_ms: 123_456_789_012_345_678,
        bid_qty: 123_456_789_123_456_789,
        ..expected
    };
    let got = parse_both(c, long.as_bytes());
    c.check(got == Some(expected), "ticker: frame above 128 bytes");
}

/// Random edits of valid frames. Returns a checksum over every verdict, so that the three
/// languages can prove they accept and reject exactly the same inputs.
fn check_mutations(c: &mut Checks, stream: &PaddedStream) -> u64 {
    const ALPHABET: &[u8; 32] = b"\"{}:,.0123456789usbBaATSYM-+ e\n\0";
    let mut rng = SplitMix64(SEED);
    let frames: Vec<&[u8]> = stream.bytes().split(|&b| b == b'\n').take(384).collect();
    let (mut acc, mut accepted, mut agree) = (FNV_BASIS, 0, true);
    for n in 0..20_000 {
        let mut text = frames[n % 384].to_vec();
        for _ in 0..1 + rng.next() % 3 {
            let at = (rng.next() % text.len() as u64) as usize;
            let byte = ALPHABET[(rng.next() & 31) as usize];
            match rng.next() % 4 {
                0 => drop(text.remove(at)),
                1 => text.insert(at, byte),
                _ => text[at] = byte,
            }
        }
        let len = text.len();
        text.push(b'\n');
        text.extend_from_slice(frames[(n + 1) % 384]);
        let s = PaddedStream::new(&text);
        // SAFETY: `len` is inside the stream.
        let frame = unsafe { s.frame(0, len) };
        let (v1, v2) = (parse_ticker_v1(frame), parse_ticker_v2(frame));
        agree &= v1 == v2;
        accepted += v2.is_some() as u32;
        acc = v2.map_or(fold(acc, REJECTED), |m| m.fold_into(acc));
    }
    c.check(agree, "mutations: v1 and v2 agree on every input");
    let both_kinds = (1_000..19_000).contains(&accepted);
    c.check(
        both_kinds,
        "mutations: inputs are both accepted and rejected",
    );
    acc
}

/// Returns the checksum of the mutation test.
pub fn parser(c: &mut Checks, stream: &PaddedStream) -> u64 {
    c.check(fnv1a_64(b"") == FNV_BASIS, "fnv1a: empty input");
    let foobar = fnv1a_64(b"foobar") == 0x8594_4171_F739_67E8;
    c.check(foobar, "fnv1a: published test vector");
    check_masks(c);
    check_fixed9(c);
    check_ticker(c);
    let (mut start, mut fast) = (0, true);
    for text in stream.bytes().split_inclusive(|&b| b == b'\n') {
        // SAFETY: the pieces are consecutive parts of the stream, and `PaddedStream`
        // guarantees that the last one ends with a newline too.
        let frame = unsafe { stream.frame(start, start + text.len() - 1) };
        let msg = parse_ticker_fast(frame);
        fast &= msg.is_some() && msg == parse_ticker_v1(frame);
        start += text.len();
    }
    c.check(fast, "ticker: the fast path takes every stream frame");
    check_mutations(c, stream)
}

fn ticker(bid_px: i64, bid_qty: i64, ask_px: i64, ask_qty: i64) -> TickerMsg {
    TickerMsg {
        bid_px,
        bid_qty,
        ask_px,
        ask_qty,
        ..TickerMsg::default()
    }
}

fn check_book(c: &mut Checks) -> u64 {
    let mut b = FlatBook::new();
    c.check(b.microprice() == 0, "book: empty book has no microprice");
    for i in 1..=10 {
        probe_book_apply(&mut b, &ticker(100 + i, i, 200 - i, 10 * i));
    }
    let bids = [110, 109, 108, 107, 106, 105, 104, 103];
    let asks = [190, 191, 192, 193, 194, 195, 196, 197];
    let (bid_qty, ask_qty) = ([10, 9, 8, 7, 6, 5, 4, 3], [100, 90, 80, 70, 60, 50, 40, 30]);
    c.check(b.bid_px == bids, "book: bids descend, ninth quote is gone");
    c.check(b.ask_px == asks, "book: asks ascend, ninth quote is gone");
    c.check(b.bid_qty == bid_qty, "book: bid quantities");
    c.check(b.ask_qty == ask_qty, "book: ask quantities");

    b.apply(&ticker(110, 77, 190, 88));
    c.check(b.bid_px == bids && b.ask_px == asks, "book: same price");
    c.check(b.bid_qty[..2] == [77, 9], "book: quantity is replaced");

    b.apply(&ticker(107, 5, 193, 6));
    let bids = [107, 106, 105, 104, 103, NO_BID, NO_BID, NO_BID];
    let asks = [193, 194, 195, 196, 197, NO_ASK, NO_ASK, NO_ASK];
    c.check(b.bid_px == bids, "book: better bids are stale");
    c.check(b.ask_px == asks, "book: better asks are stale");

    b.apply(&ticker(107, 0, 194, 0));
    c.check(b.best_bid_px() == 106, "book: quantity 0 removes the bid");
    c.check(b.best_ask_px() == 195, "book: quantity 0 removes the ask");
    b.apply(&ticker(1, 0, 1_000, 0));
    c.check(b.bid_qty == [0; LEVELS], "book: all bids removed");
    c.check(b.ask_qty == [0; LEVELS], "book: all asks removed");
    c.check(b.microprice() == 0, "book: emptied book has no microprice");

    // Reference model: a sorted list with the same rule, written without the window trick.
    // Both sides draw from the same prices, so about half of the tickers are crossed.
    let mut rng = SplitMix64(SEED);
    let mut b = FlatBook::new();
    let mut model: [Vec<(i64, i64)>; 2] = [vec![], vec![]];
    let (mut acc, mut crossed, mut ok) = (FNV_BASIS, 0, true);
    for _ in 0..20_000 {
        let mut draw = |n: u64| (rng.next() % n) as i64;
        let m = ticker(1 + draw(40), draw(5), 1 + draw(40), draw(5));
        crossed += (m.bid_px >= m.ask_px) as u32;
        b.apply(&m);
        model[0].retain(|level| level.0 < m.bid_px);
        model[1].retain(|level| level.0 > m.ask_px);
        for (side, level) in model
            .iter_mut()
            .zip([(m.bid_px, m.bid_qty), (m.ask_px, m.ask_qty)])
        {
            if level.1 > 0 {
                side.insert(0, level);
            }
            side.truncate(LEVELS);
        }
        for i in 0..LEVELS {
            let bid = *model[0].get(i).unwrap_or(&(NO_BID, 0));
            let ask = *model[1].get(i).unwrap_or(&(NO_ASK, 0));
            ok &= bid == (b.bid_px[i], b.bid_qty[i]) && ask == (b.ask_px[i], b.ask_qty[i]);
        }
        acc = fold(b.fold_depth(acc), b.microprice() as u64);
    }
    c.check(ok, "book: equals the reference model");
    let both_kinds = (5_000..15_000).contains(&crossed);
    c.check(both_kinds, "book: crossed and uncrossed tickers were drawn");
    acc
}

fn check_microprice(c: &mut Checks) {
    const MAX: i64 = 999_999_999_999_999_999;
    for (bid_px, bid_qty, ask_px, ask_qty, expected) in [
        (100, 0, 200, 0, 0),
        (100, -5, 200, 5, 0),
        (100, 1, 200, 1, 150),
        (100, 3, 200, 1, 175),
        (100, 1, 200, 2, 133),
        (100, 0, 200, 5, 100),
        (MAX - 2, MAX, MAX, MAX, MAX - 1),
    ] {
        let got = compute_microprice(bid_px, bid_qty, ask_px, ask_qty);
        c.check(got == expected, "microprice: expected value");
    }
    let mut rng = SplitMix64(SEED);
    let mut ok = true;
    for _ in 0..20_000 {
        // Magnitudes from 1 to 63 bits, so both the 64-bit and the 128-bit path run.
        let [a, b, x, y] = [(); 4].map(|()| {
            let shift = 1 + rng.next() % 63;
            (rng.next() >> shift) as i64
        });
        ok &= compute_microprice(a, x, b, y) == microprice_i128(a, x, b, y);
    }
    c.check(ok, "microprice: equals the 128-bit definition");
}

fn check_ring(c: &mut Checks) {
    let event = |i: u64| BookEvent {
        update_id: i,
        bid_px: i as i64 * 3,
        ask_px: i as i64 * 5,
        microprice: !(i as i64),
    };
    let mut ring = SpscRing::<65_536>::boxed();
    let (mut tx, mut rx) = ring.split();
    c.check(rx.try_pop().is_none(), "ring: pop on empty fails");
    let mut ok = true;
    for lap in 0..3 {
        // Start every lap off the slot boundary, so the fill wraps around.
        for i in 0..1_000 * lap {
            ok &= tx.try_push(event(i)) && rx.try_pop() == Some(event(i));
        }
        ok &= (0..65_536).all(|i| probe_ring_push(&mut tx, &event(i)));
        ok &= !tx.try_push(event(0));
        ok &= (0..65_536).all(|i| rx.try_pop() == Some(event(i)));
        ok &= rx.try_pop().is_none();
    }
    c.check(ok, "ring: fill, reject, drain and wrap around");

    const EVENTS: u64 = 1_000_000;
    let ordered = std::thread::scope(|s| {
        s.spawn(move || {
            for i in 0..EVENTS {
                while !tx.try_push(event(i)) {
                    spin_loop();
                }
            }
        });
        // Drains everything even after a mismatch, so the producer can always finish.
        (0..EVENTS).fold(true, |ok, i| {
            loop {
                if let Some(got) = rx.try_pop() {
                    break ok & (got == event(i));
                }
                spin_loop();
            }
        })
    });
    c.check(ordered, "ring: two threads, one million events in order");
}

/// Returns the checksum of the random ladder updates.
pub fn book_ring(c: &mut Checks) -> u64 {
    let ladder = check_book(c);
    check_microprice(c);
    check_ring(c);
    ladder
}

/// A stream without its final newline gives the same frames as the complete one, in every
/// stage. `stages` runs all of them and returns their checksums.
pub fn streams(c: &mut Checks, stages: impl Fn(&PaddedStream) -> [u64; 7]) {
    let full = generate_synthetic_stream(3);
    let bytes = full.bytes();
    let cut = PaddedStream::new(&bytes[..bytes.len() - 1]);
    c.check(cut.bytes() == bytes, "stream: a missing newline is added");
    for (a, b) in stages(&cut).into_iter().zip(stages(&full)) {
        c.check(a == b, "stream: the last frame is not lost");
    }
    let empty = PaddedStream::new(b"");
    c.check(empty.bytes().is_empty(), "stream: empty stays empty");
    let none = stages(&empty) == [FNV_BASIS; 7];
    c.check(none, "stream: an empty stream has no frames");
    let blank = stages(&PaddedStream::new(b"\n"));
    let rejected = blank[1..] == [fold(FNV_BASIS, REJECTED); 6];
    c.check(rejected, "stream: an empty line is one rejected frame");
}
