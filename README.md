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

The same market-data hot path, written three times: in Zig 0.17, C++26 and Rust 1.101. Each version
finds the frames of a JSON book-ticker feed, parses them, keeps the last eight uncrossed best quotes
per side in a flat ladder, computes an integer microprice and passes the result through a lock-free
ring. Only the standard libraries, SIMD intrinsics and at most two lines of inline assembly per
language (zero in Rust 1.101) are used.

The three programs must produce bit-for-bit equal results for the same input. Every stage folds the
whole parsed message into its checksum, so the timings compare equal work, and a check of the machine
code confirms it. Each program also carries a plain scalar parser (`v1`) next to the fixed-layout
parser (`v2`), and the two must agree on every input, including malformed ones.

## Results

![hft-hotpath-rosetta v0.2.0 benchmark waterfall and automated machine-code gate overview](docs/assets/hft-hotpath-rosetta-v020-overview.png)

Apple M3 Ultra, nanoseconds per message, median [min..max] of 12 interleaved runs:

| Stage (ns per message) | Zig | C++26 | Rust | Spread of medians |
| :--- | ---: | ---: | ---: | ---: |
| `scan_newlines_v1` | 3.25 [2.92..3.64] | 2.97 [2.65..3.14] | 3.31 [2.91..3.61] | 0.34 |
| `parse_v1` | 96.68 [86.89..105.82] | 91.20 [82.19..94.89] | 88.47 [79.50..93.04] | 8.21 |
| `parse_v2` | 31.50 [28.84..34.68] | 32.40 [29.69..33.87] | 30.72 [28.44..34.14] | 1.68 |
| `parse_v2_book` | 37.90 [34.75..42.09] | 38.93 [35.53..40.99] | 38.07 [35.26..40.72] | 1.04 |
| `parse_v2_book_microprice` | 39.38 [35.59..43.21] | 39.76 [36.62..42.10] | 39.27 [35.74..43.26] | 0.49 |
| `full_v2_book_microprice_ring` | 40.25 [38.04..45.84] | 42.77 [38.70..44.36] | 42.44 [40.09..46.42] | 2.52 |
| `full_v1_book_microprice_ring` | 106.78 [96.17..115.51] | 101.68 [95.14..109.80] | 99.74 [89.73..107.19] | 7.04 |

| Speedup of medians | Zig | C++26 | Rust |
| :--- | ---: | ---: | ---: |
| `parse_v1` / `parse_v2` | 3.07x | 2.81x | 2.88x |
| `full_v1_book_microprice_ring` / `full_v2_book_microprice_ring` | 2.65x | 2.38x | 2.35x |

The fixed-layout parser (`v2`: SIMD quote mask, one schema branch, SWAR numbers) is 2.81x to 3.07x
faster than the order-agnostic scalar parser (`v1`), which is a plain baseline and not a tuned one.
The whole pipeline is 2.35x to 2.65x faster. In every `v2` row the medians of the three languages
are at most 2.52 ns apart and their ranges overlap, so these numbers do not rank the languages.

`scan_newlines_v1` is the SIMD scan that both parsers share. `_v1` is its version, not "scalar".

[docs/BENCHMARKS.md](docs/BENCHMARKS.md) has the method, the limits of these numbers and the command
that recomputes them from the [raw data](benchmarks/data/cost_model_m3_ultra.jsonl).

## The patterns

| Pattern | Zig | C++26 | Rust |
| :--- | :--- | :--- | :--- |
| 64-byte SIMD mask | [`eqMask64`](zig/src/simd.zig#L21) | [`eq_mask_64`](cpp26/include/simd_parser.hpp#L191) | [`eq_mask_64`](rust/src/simd_parser.rs#L195) |
| Quote iterator | [`QuoteIter`](zig/src/simd.zig#L50) | [`QuoteIter`](cpp26/include/simd_parser.hpp#L216) | [`QuoteIter`](rust/src/simd_parser.rs#L250) |
| One-branch schema check | [`parseTickerFast`](zig/src/parser.zig#L321) | [`parse_ticker_fast`](cpp26/include/simd_parser.hpp#L406) | [`parse_ticker_fast`](rust/src/simd_parser.rs#L468) |
| SWAR fixed-point number | [`parseFixed9V2`](zig/src/parser.zig#L239) | [`parse_fixed9_v2`](cpp26/include/simd_parser.hpp#L306) | [`parse_fixed9_v2`](rust/src/simd_parser.rs#L352) |
| Scalar baseline | [`parseTickerV1`](zig/src/parser.zig#L269) | [`parse_ticker_v1`](cpp26/include/simd_parser.hpp#L342) | [`parse_ticker_v1`](rust/src/simd_parser.rs#L410) |
| Vector without `memset` | [`InplaceVec`](zig/src/containers.zig#L27) | [`InplaceVector`](cpp26/include/hft_containers.hpp#L19) | [`InplaceVec`](rust/src/containers.rs#L6) |
| Stable-slot pool | [`FixedHive`](zig/src/containers.zig#L68) | [`FixedHive`](cpp26/include/hft_containers.hpp#L73) | [`FixedHive`](rust/src/containers.rs#L74) |
| Top-8 quote ladder | [`FlatBook`](zig/src/book_ring.zig#L19) | [`FlatBook`](cpp26/include/book_ring.hpp#L72) | [`FlatBook`](rust/src/book_ring.rs#L19) |
| Integer microprice | [`computeMicroprice`](zig/src/book_ring.zig#L86) | [`compute_microprice`](cpp26/include/book_ring.hpp#L57) | [`compute_microprice`](rust/src/book_ring.rs#L111) |
| SPSC ring | [`SpscRing`](zig/src/book_ring.zig#L135) | [`SpscRing`](cpp26/include/book_ring.hpp#L139) | [`SpscRing`](rust/src/book_ring.rs#L174) |
| Pipeline stages | [`run`](zig/src/main.zig#L49) | [`run`](cpp26/src/main.cpp#L70) | [`run`](rust/src/main.rs#L79) |

[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) explains each pattern and the invariant that makes it
safe.

The C++ version is built with `-std=c++26`. It does not use `std::inplace_vector`, `std::hive` or
`std::simd`, so that the three versions keep the same shape and build with the standard libraries
that ship today.

## Quickstart

Requirements: Zig 0.17.1, Rust 1.101.0 through `rustup`, a Clang that accepts `-std=c++26` (tested
with 22 and 23), `make` and `jq`. On x86_64 the CPU needs AVX2. On macOS the C++ build expects
Homebrew LLVM; set `CXX` to use another compiler.

```sh
./scripts/verify-all.sh   # build, test and compare all three implementations
./scripts/check-asm.sh    # check the machine code of the hot paths
./scripts/run-bench.sh    # interleaved benchmark into bench-out/, waits for an idle host
```

A single implementation:

```sh
cd rust && cargo +1.101.0 build --release && ./target/release/hft_rosetta_rust --verify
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
