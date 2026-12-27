//! Seven-stage market-data pipeline: self-verification and cost model.

mod book_ring;
mod checks;
mod containers;
mod simd_parser;

use core::hint::black_box;
use std::process::ExitCode;
use std::time::{Duration, Instant};

use book_ring::{BookEvent, FlatBook, SpscRing};
use checks::Checks;
use containers::InplaceVec;
use simd_parser::{
    FNV_BASIS, NUM_SYMBOLS, PaddedStream, REJECTED, eq_mask_64, fnv1a_64, fold,
    generate_synthetic_stream, parse_ticker_v1, parse_ticker_v2,
};

const COST_BATCH_MSGS: usize = 384;
const PARITY_MSGS: usize = 10_000;
const LINE_CAP: usize = 512;

/// State that outlives a batch: one book per symbol and the output ring.
struct Pipeline {
    books: [FlatBook; NUM_SYMBOLS],
    ring: Box<SpscRing<65_536>>,
}

impl Pipeline {
    fn new() -> Self {
        Self {
            books: [const { FlatBook::new() }; NUM_SYMBOLS],
            ring: SpscRing::boxed(),
        }
    }
}

/// Collects newline offsets from `pos` on until the stream ends or the next block might not
/// fit into `ends`. Returns the position to continue from.
#[inline(always)]
fn scan_newlines(s: &PaddedStream, mut pos: usize, ends: &mut InplaceVec<u32, LINE_CAP>) -> usize {
    let len = s.bytes().len();
    while pos < len && ends.len() <= LINE_CAP - 64 {
        // SAFETY: `pos` is inside the stream and `PARSE_WINDOW` bytes follow it.
        let mut w = unsafe { eq_mask_64(s.window(pos), b'\n') };
        while w != 0 {
            // SAFETY: at least 64 slots were free before this block.
            unsafe { ends.push_unchecked((pos + w.trailing_zeros() as usize) as u32) };
            w &= w - 1;
        }
        pos += 64;
    }
    pos
}

/// Calls `f(start, end)` for every newline-terminated frame.
#[inline(always)]
fn for_each_frame(s: &PaddedStream, mut f: impl FnMut(usize, usize)) {
    let (mut pos, mut start) = (0, 0);
    while pos < s.bytes().len() {
        let mut ends = InplaceVec::new();
        pos = scan_newlines(s, pos, &mut ends);
        for &end in ends.as_slice() {
            f(start, end as usize);
            start = end as usize + 1;
        }
    }
}

const PARSE: u8 = 0;
const BOOK: u8 = 1;
const MICROPRICE: u8 = 2;
const RING: u8 = 3;

/// Runs the pipeline up to `DEPTH`. Every stage folds the whole message and then its own output,
/// so no stage lets the compiler drop a part of the parsing that another stage pays for.
#[inline(always)]
fn run<const DEPTH: u8, const SIMD: bool>(p: &mut Pipeline, s: &PaddedStream) -> u64 {
    let mut acc = FNV_BASIS;
    let (mut tx, mut rx) = p.ring.split();
    for_each_frame(s, |start, end| {
        // SAFETY: newline offsets ascend and lie inside the stream.
        let frame = unsafe { s.frame(start, end) };
        let parsed = if SIMD {
            parse_ticker_v2(frame)
        } else {
            parse_ticker_v1(frame)
        };
        let Some(m) = parsed else {
            acc = fold(acc, REJECTED);
            return;
        };
        acc = m.fold_into(acc);
        if DEPTH == PARSE {
            return;
        }
        let book = &mut p.books[m.symbol_id as usize % NUM_SYMBOLS];
        book.apply(&m);
        if DEPTH == BOOK {
            acc = fold(acc, book.best_bid_px() as u64);
            acc = fold(acc, book.best_ask_px() as u64);
            acc = fold(acc, book.best_bid_qty() as u64);
            acc = fold(acc, book.best_ask_qty() as u64);
            return;
        }
        let microprice = book.microprice();
        if DEPTH == MICROPRICE {
            acc = fold(acc, microprice as u64);
            return;
        }
        tx.try_push(BookEvent {
            update_id: m.update_id,
            bid_px: book.best_bid_px(),
            ask_px: book.best_ask_px(),
            microprice,
        });
        acc = rx
            .try_pop()
            .map_or(fold(acc, REJECTED), |e| e.fold_into(acc));
    });
    acc
}

fn scan(_: &mut Pipeline, s: &PaddedStream) -> u64 {
    let mut acc = FNV_BASIS;
    for_each_frame(s, |_, end| acc = fold(acc, end as u64));
    acc
}

type Stage = fn(&mut Pipeline, &PaddedStream) -> u64;

/// Declares the stages unmangled and never inlined, so that `scripts/check-asm.sh` inspects
/// exactly the code that is measured.
macro_rules! stages {
    ($($symbol:ident = $name:literal: $body:expr;)+) => {
        $(
            #[unsafe(no_mangle)]
            #[inline(never)]
            #[optimize(speed)]
            fn $symbol(p: &mut Pipeline, s: &PaddedStream) -> u64 {
                $body(p, s)
            }
        )+
        const STAGES: [(&str, Stage); 7] = [$(($name, $symbol)),+];
    };
}

stages! {
    stage_scan_newlines_v1 = "scan_newlines_v1": scan;
    stage_parse_v1 = "parse_v1": run::<PARSE, false>;
    stage_parse_v2 = "parse_v2": run::<PARSE, true>;
    stage_parse_v2_book = "parse_v2_book": run::<BOOK, true>;
    stage_parse_v2_book_microprice = "parse_v2_book_microprice": run::<MICROPRICE, true>;
    stage_full_v2_book_microprice_ring = "full_v2_book_microprice_ring": run::<RING, true>;
    stage_full_v1_book_microprice_ring = "full_v1_book_microprice_ring": run::<RING, false>;
}

/// Runs every stage twice on a fresh pipeline. The second pass must repeat the checksum.
/// Returns the checksums and the state of all books.
fn run_stages(c: &mut Checks, s: &PaddedStream) -> ([u64; 7], u64) {
    let mut depth = 0;
    let sums = STAGES.map(|(_, stage)| {
        let mut p = Pipeline::new();
        let sum = stage(&mut p, s);
        c.check(stage(&mut p, s) == sum, "stage: second pass is identical");
        depth = p.books.iter().fold(FNV_BASIS, |acc, b| b.fold_depth(acc));
        sum
    });
    c.check(sums[1] == sums[2], "stage: parse_v1 equals parse_v2");
    c.check(sums[5] == sums[6], "stage: full_v2 equals full_v1");
    (sums, depth)
}

/// One JSON object: message count, fixture hash and the seven stage checksums.
fn golden(c: &mut Checks, n_msgs: usize) -> (String, u64) {
    let s = generate_synthetic_stream(n_msgs);
    let (sums, depth) = run_stages(c, &s);
    let list: Vec<String> = STAGES
        .iter()
        .zip(sums)
        .map(|((name, _), sum)| format!(r#""{name}":"{sum:#018x}""#))
        .collect();
    let hash = fnv1a_64(s.bytes());
    let (bytes, list) = (s.bytes().len(), list.join(","));
    let json = format!(
        r#"{{"msgs":{n_msgs},"bytes":{bytes},"fixture_hash":"{hash:#018x}","parity_checksum":{{{list}}}}}"#
    );
    (json, depth)
}

fn check_streams(c: &mut Checks) {
    checks::streams(c, |s| {
        STAGES.map(|(_, stage)| stage(&mut Pipeline::new(), s))
    });
}

fn verify() -> ExitCode {
    let mut c = Checks::default();
    checks::containers(&mut c);
    let ladder = checks::book_ring(&mut c);
    let mutations = checks::parser(&mut c, &generate_synthetic_stream(PARITY_MSGS));
    check_streams(&mut c);
    let (parity, depth) = golden(&mut c, PARITY_MSGS);
    let (batch, _) = golden(&mut c, COST_BATCH_MSGS);
    println!(
        r#"{{"lang":"rust","verify":"{}","checks_passed":{},"checks_failed":{},"parity":{parity},"batch":{batch},"book_depth_checksum":"{depth:#018x}","crossed_book_checksum":"{ladder:#018x}","mutation_checksum":"{mutations:#018x}"}}"#,
        if c.failed == 0 { "pass" } else { "fail" },
        c.passed,
        c.failed,
    );
    ExitCode::from((c.failed != 0) as u8)
}

struct BenchArgs {
    runs: u64,
    iters: u64,
    warmup_ms: u64,
    json: bool,
}

fn bench(args: &BenchArgs) -> ExitCode {
    let s = generate_synthetic_stream(COST_BATCH_MSGS);
    let mut p = Pipeline::new();
    let msgs = args.iters * COST_BATCH_MSGS as u64;
    for run in 1..=args.runs {
        for (name, stage) in STAGES {
            let warmup = Instant::now();
            let expected = stage(&mut p, &s);
            while warmup.elapsed() < Duration::from_millis(args.warmup_ms) {
                black_box(stage(black_box(&mut p), black_box(&s)));
            }
            let mut stable = true;
            let start = Instant::now();
            for _ in 0..args.iters {
                stable &= stage(black_box(&mut p), black_box(&s)) == expected;
            }
            let ns = start.elapsed().as_nanos();
            if !stable {
                eprintln!("FAIL {name}: checksum changed between iterations");
                return ExitCode::FAILURE;
            }
            let per_msg = ns as f64 / msgs as f64;
            if args.json {
                println!(
                    r#"{{"lang":"rust","run":{run},"stage":"{name}","msgs":{msgs},"elapsed_ns":{ns},"ns_per_msg":{per_msg:.4},"checksum":"{expected:#018x}"}}"#
                );
            } else {
                println!("rust  run {run:>2}  {name:<30} {per_msg:>8.3} ns/msg");
            }
        }
    }
    ExitCode::SUCCESS
}

fn parse_bench_args(mut args: impl Iterator<Item = String>) -> Option<BenchArgs> {
    let mut parsed = BenchArgs {
        runs: 1,
        iters: 2_000,
        warmup_ms: 40,
        json: false,
    };
    while let Some(flag) = args.next() {
        let slot = match flag.as_str() {
            "--runs" => &mut parsed.runs,
            "--iters" => &mut parsed.iters,
            "--warmup-ms" => &mut parsed.warmup_ms,
            "--json" => {
                parsed.json = true;
                continue;
            }
            _ => return None,
        };
        *slot = args.next()?.parse().ok()?;
    }
    (parsed.iters > 0).then_some(parsed)
}

fn main() -> ExitCode {
    let mut args = std::env::args().skip(1);
    match args.next().as_deref() {
        Some("--verify") if args.next().is_none() => return verify(),
        Some("--bench") => {
            if let Some(parsed) = parse_bench_args(args) {
                return bench(&parsed);
            }
        }
        _ => {}
    }
    eprintln!("usage: --verify | --bench [--runs R] [--iters I] [--warmup-ms W] [--json]");
    ExitCode::from(2)
}

/// The same checks as `--verify`, with overflow checks and debug assertions.
#[cfg(test)]
mod tests {
    use super::*;

    fn all_pass(group: impl FnOnce(&mut Checks)) {
        let mut c = Checks::default();
        group(&mut c);
        assert!(c.passed > 0 && c.failed == 0);
    }

    #[test]
    fn containers() {
        all_pass(checks::containers);
    }

    #[test]
    fn book_ring() {
        all_pass(|c| {
            checks::book_ring(c);
        });
    }

    #[test]
    fn simd_parser() {
        all_pass(|c| {
            checks::parser(c, &generate_synthetic_stream(PARITY_MSGS));
        });
    }

    #[test]
    fn stages() {
        all_pass(|c| {
            check_streams(c);
            golden(c, PARITY_MSGS);
        });
    }
}
