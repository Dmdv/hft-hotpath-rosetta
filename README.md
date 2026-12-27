# hft-hotpath-rosetta

> [!IMPORTANT]
> **This is a curated public showcase, not a trading system.** It demonstrates the hot-path patterns
> used in a larger private multi-language market-data gateway (`hft-rosetta-gateway`), rewritten from
> scratch for publication.
>
> **What stays private:** the production daemon, the live exchange, TLS and WebSocket connectors,
> the alpha and portfolio-risk models, the custom engine and its write-ahead log, the PnL and
> backtest reports, and the deployment configuration.
>
> **All market data here is synthetic.** A seeded generator produces it for the symbols `SYM00` to
> `SYM15`. There are no real quotes, venues or endpoints.

[![CI](https://github.com/Dmdv/hft-hotpath-rosetta/actions/workflows/ci.yml/badge.svg)](https://github.com/Dmdv/hft-hotpath-rosetta/actions/workflows/ci.yml)
[![License](https://img.shields.io/badge/license-MIT%20OR%20Apache--2.0-blue)](#license)

The same market-data hot path, written three times: in Zig 0.17, C++26 and Rust 1.96. Each version
finds the frames of a JSON book-ticker feed, parses them, keeps the last eight uncrossed best quotes
per side in a flat ladder, computes an integer microprice and passes the result through a lock-free
ring. Only the standard libraries, SIMD intrinsics and at most two lines of inline assembly per
language are used.

The three programs must produce bit-for-bit equal results for the same input. Every stage folds the
whole parsed message into its checksum, so the timings compare equal work, and a check of the machine
code confirms it. Each program also carries a plain scalar parser (`v1`) next to the fixed-layout
parser (`v2`), and the two must agree on every input, including malformed ones.

## Results

![hft-hotpath-rosetta v0.1.0 benchmark waterfall and automated machine-code gate overview](docs/assets/hft-hotpath-rosetta-v010-overview.png)

Apple M3 Ultra, nanoseconds per message, median [min..max] of 12 interleaved runs:

| Stage (ns per message) | Zig | C++26 | Rust | Spread of medians |
| :--- | ---: | ---: | ---: | ---: |
| `scan_newlines_v1` | 2.98 [2.91..3.22] | 2.73 [2.65..3.06] | 3.20 [3.05..3.60] | 0.47 |
| `parse_v1` | 88.28 [85.90..92.78] | 82.82 [80.40..109.09] | 81.93 [78.65..94.26] | 6.34 |
| `parse_v2` | 29.11 [28.41..30.59] | 29.92 [28.69..38.56] | 29.08 [27.63..32.01] | 0.84 |
| `parse_v2_book` | 36.67 [34.24..37.62] | 37.43 [34.67..46.62] | 36.27 [33.65..39.84] | 1.15 |
| `parse_v2_book_microprice` | 36.78 [35.36..38.81] | 39.01 [35.90..48.27] | 36.39 [35.11..40.97] | 2.63 |
| `full_v2_book_microprice_ring` | 39.82 [37.45..42.16] | 39.69 [38.09..48.72] | 39.42 [37.87..43.49] | 0.40 |
| `full_v1_book_microprice_ring` | 98.57 [94.07..108.31] | 92.64 [90.11..116.45] | 89.90 [86.91..100.21] | 8.67 |

| Speedup of medians | Zig | C++26 | Rust |
| :--- | ---: | ---: | ---: |
| `parse_v1` / `parse_v2` | 3.03x | 2.77x | 2.82x |
| `full_v1_book_microprice_ring` / `full_v2_book_microprice_ring` | 2.48x | 2.33x | 2.28x |

The fixed-layout parser (`v2`: SIMD quote mask, one schema branch, SWAR numbers) is 2.77x to 3.03x
faster than the order-agnostic scalar parser (`v1`), which is a plain baseline and not a tuned one.
The whole pipeline is 2.28x to 2.48x faster. In every `v2` row the medians of the three languages
are at most 2.63 ns apart and their ranges overlap, so these numbers do not rank the languages.

`scan_newlines_v1` is the SIMD scan that both parsers share. `_v1` is its version, not "scalar".

[docs/BENCHMARKS.md](docs/BENCHMARKS.md) has the method, the limits of these numbers and the command
that recomputes them from the [raw data](benchmarks/data/cost_model_m3_ultra.jsonl).

## The patterns

| Pattern | Zig | C++26 | Rust |
| :--- | :--- | :--- | :--- |
| 64-byte SIMD mask | [`eqMask64`](zig/src/simd.zig#L21) | [`eq_mask_64`](cpp26/include/simd_parser.hpp#L191) | [`eq_mask_64`](rust/src/simd_parser.rs#L195) |
| Quote iterator | [`QuoteIter`](zig/src/simd.zig#L50) | [`QuoteIter`](cpp26/include/simd_parser.hpp#L216) | [`QuoteIter`](rust/src/simd_parser.rs#L263) |
| One-branch schema check | [`parseTickerFast`](zig/src/parser.zig#L321) | [`parse_ticker_fast`](cpp26/include/simd_parser.hpp#L406) | [`parse_ticker_fast`](rust/src/simd_parser.rs#L478) |
| SWAR fixed-point number | [`parseFixed9V2`](zig/src/parser.zig#L239) | [`parse_fixed9_v2`](cpp26/include/simd_parser.hpp#L306) | [`parse_fixed9_v2`](rust/src/simd_parser.rs#L365) |
| Scalar baseline | [`parseTickerV1`](zig/src/parser.zig#L269) | [`parse_ticker_v1`](cpp26/include/simd_parser.hpp#L342) | [`parse_ticker_v1`](rust/src/simd_parser.rs#L420) |
| Vector without `memset` | [`InplaceVec`](zig/src/containers.zig#L27) | [`InplaceVector`](cpp26/include/hft_containers.hpp#L19) | [`InplaceVec`](rust/src/containers.rs#L6) |
| Stable-slot pool | [`FixedHive`](zig/src/containers.zig#L68) | [`FixedHive`](cpp26/include/hft_containers.hpp#L73) | [`FixedHive`](rust/src/containers.rs#L74) |
| Top-8 quote ladder | [`FlatBook`](zig/src/book_ring.zig#L19) | [`FlatBook`](cpp26/include/book_ring.hpp#L72) | [`FlatBook`](rust/src/book_ring.rs#L19) |
| Integer microprice | [`computeMicroprice`](zig/src/book_ring.zig#L86) | [`compute_microprice`](cpp26/include/book_ring.hpp#L57) | [`compute_microprice`](rust/src/book_ring.rs#L111) |
| SPSC ring | [`SpscRing`](zig/src/book_ring.zig#L135) | [`SpscRing`](cpp26/include/book_ring.hpp#L139) | [`SpscRing`](rust/src/book_ring.rs#L173) |
| Pipeline stages | [`run`](zig/src/main.zig#L49) | [`run`](cpp26/src/main.cpp#L70) | [`run`](rust/src/main.rs#L79) |

[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) explains each pattern and the invariant that makes it
safe.

The C++ version is built with `-std=c++26`. It does not use `std::inplace_vector`, `std::hive` or
`std::simd`, so that the three versions keep the same shape and build with the standard libraries
that ship today.

## Quickstart

Requirements: Zig 0.17.1, Rust 1.96.0 through `rustup`, a Clang that accepts `-std=c++26` (tested
with 22 and 23), `make` and `jq`. On x86_64 the CPU needs AVX2. On macOS the C++ build expects
Homebrew LLVM; set `CXX` to use another compiler.

```sh
./scripts/verify-all.sh   # build, test and compare all three implementations
./scripts/check-asm.sh    # check the machine code of the hot paths
./scripts/run-bench.sh    # interleaved benchmark into bench-out/, waits for an idle host
```

A single implementation:

```sh
cd rust && cargo +1.96.0 build --release && ./target/release/hft_rosetta_rust --verify
make -C cpp26 && ./cpp26/bin/hft_rosetta_cpp26 --verify
cd zig && zig build -Doptimize=ReleaseFast && ./zig-out/bin/hft_rosetta_zig --verify
```

`--bench` prints the cost model of one implementation.

## What is checked

CI runs the first two scripts on Linux x86_64 (AVX2) and Linux arm64 (NEON) for every push. The
published timings come from macOS arm64, where the same scripts pass.

- **Parity:** the hash of the generated feed, seven stage checksums over 10,000 messages, every slot
  of all quote ladders, 20,000 random ladder updates with crossed and uncrossed prices, and the
  verdicts on 20,000 randomly damaged frames are equal in all three languages.
- **Self-checks:** `--verify` runs the same 376 checks in every language. They also run with
  overflow checks in Rust, address and undefined-behavior sanitizers in C++ and runtime safety in
  Zig.
- **Machine code:** the scan and `v2` stages leave their own code only for the documented scalar
  fallbacks. That excludes library calls, allocations, panics and indirect calls. They contain the
  exact expected number of SIMD instructions, and every `v2` stage converts all digits of a message.
  Control functions with a library call, an allocation, an indirect call and a bounds check prove
  that the rule rejects them.
- **Pages:** every line anchor and every table on these pages is compared with the sources and the
  raw data.

## Limits

- The parser is for one compact frame layout. It is not a general JSON parser.
- The ladder is not market depth. A book ticker carries the best bid and ask only.
- The benchmark is a throughput measurement on one thread with warm caches. It says nothing about
  tail latency, network I/O or cross-core transfer.
- The AVX2 path is tested in CI but has no published timings.

## Prior art

The building blocks are known techniques. This repository puts them side by side in three languages.

- **64-byte NEON mask:** `simd8x64<bool>::to_bitmask` in the arm64 kernel of
  [simdjson](https://github.com/simdjson/simdjson).
- **Eight digits in three multiplications:** Daniel Lemire,
  [Quickly parsing eight digits](https://lemire.me/blog/2018/10/03/quickly-parsing-eight-digits/),
  also `parse_eight_digits_unrolled` in simdjson.
- **Test for eight ASCII digits:** `is_made_of_eight_digits_fast` in
  [fast_float](https://github.com/fastfloat/fast_float).
- **Ring with cached indices:** Erik Rigtorp's [SPSCQueue](https://github.com/rigtorp/SPSCQueue).

## License

Licensed under either of [Apache License, Version 2.0](LICENSE-APACHE) or [MIT license](LICENSE-MIT)
at your option.
