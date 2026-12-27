# Benchmarks

These numbers describe the synthetic feed and the public code in this repository. They are not
measurements of the private gateway.

## Results

Nanoseconds per message, median [min..max] of 12 runs. Lower is better.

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

`scan_newlines_v1` is the SIMD scan that both parsers use; `_v1` is its version, not "scalar".

What the tables show:

- `v2` beats `v1` in every language: 2.81x to 3.07x for parsing, 2.35x to 2.65x for the whole
  pipeline. The gain is that of the fixed layout, the quote mask, the single schema branch and the
  SWAR numbers together, over a scalar parser that accepts any key order. Their shares are not
  measured separately.
- In the four `v2` rows the medians of the three languages are 0.49 to 2.52 ns apart, and the ranges
  overlap in every row. The data does not rank the languages.
- In the two `v1` rows the medians are 8.21 and 7.04 ns apart, and the ranges overlap as well. The
  cause has not been isolated. These rows also depend on the build: an earlier pre-release build
  with the same scalar parser source measured a 111.76 ns Rust `parse_v1` median.

## Setup

| | |
| :--- | :--- |
| Host | Apple M3 Ultra, 32 logical CPUs (24 performance, 8 efficiency), macOS 27.2.1 |
| Date | 2026-12-27 |
| Source revision | `a055682` |
| Zig | 0.17.1 (LLVM 22.1.8) |
| C++26 | Homebrew clang version 23.1.7 |
| Rust | rustc 1.101.0 (4fe83d837 2026-12-22) (LLVM 23.1.8) |
| Batch | 384 messages, 46540 bytes, FNV-1a `0xe391d17c9dbf21be` |
| Load | Shared host: 80% to 94% of the CPUs idle before each start (not observed during a run) |

Flags: `-Doptimize=ReleaseFast` for Zig, `-std=c++26 -O3 -mcpu=native -flto` for C++, and
`opt-level = 3`, `lto = "fat"`, `codegen-units = 1`, `panic = "abort"`, `trim-paths = "object"`,
`target-cpu=native` for Rust (with `#[optimize(speed)]` on stages/probes and `#[optimize(size)]` on
the four cold fallback wrappers).

## Method

- Each round starts all three binaries once, one after another, and the order rotates:
  Zig, C++26, Rust; then C++26, Rust, Zig; then Rust, Zig, C++26. 12 rounds put every language
  into every position 4 times.
- Before every start the script measures the idle CPU share of the host for one second and waits
  until it reaches the required minimum. The value is stored in each row as `host_idle_pct`.
- Every stage first runs for 40 ms without timing, then 2,000 times over the same batch of 384
  messages: 768,000 messages per stage and run. The row holds the elapsed time divided by that count.
- Every pass must return the same checksum, and every row must carry the checksum that `--verify`
  computed for its stage. 252 of 252 rows do.
- From `parse_v1` on, every stage folds the whole message and then its own output. `check-asm.sh`
  confirms that all `v2` stages of all three binaries convert the same twelve digit groups per
  message.
- The tables show medians with the full range, not the best run.

## What the numbers do not say

- **They are averages, not latencies.** 768,000 messages are timed as one block. There are no
  percentiles.
- **The batch is small and repeats.** It has 46,540 bytes and stays in the L1 data cache, and the
  branch predictor can learn it. New data would cost more, above all in the scalar parser with its
  many data-dependent branches.
- **The difference between two stages is not the exact cost of one step.** Each stage also folds its
  own output (4 values after the ladder, 1 after the microprice, 4 after the ring), and a modern core
  overlaps the steps.
- **The ladder update may cost more in latency than in throughput.** It has no data-dependent branch,
  but it loads a window at a data-dependent offset from bytes that it has just stored. A throughput
  loop overlaps that store-to-load dependency with the next message; its latency per message is not
  isolated here.
- **The ring is used by one thread here.** Push and pop follow each other on the same core. The
  benefit of the 128-byte separation appears only between two cores and is not measured. On arm64
  the push and the pop each execute a full barrier (`dmb ish`). On the M3 its cost is below the
  noise of this benchmark; it was not measured on other cores.
- **`v1` is a plain scalar parser** that accepts the keys in any order. It is not a tuned one and not
  a JSON library. The speedup is relative to that baseline.
- **macOS offers no core pinning,** so the scheduler chooses the cores.
- **There are no x86_64 timings.** CI checks results and machine code there, not speed.

## Reproduce

```sh
./scripts/run-bench.sh
```

The script writes to `bench-out/local.jsonl` and prints the tables above for that file. It refuses to
measure while the host is less than 80% idle; `--min-idle` changes the limit.

Recompute the published medians from the raw rows:

```sh
jq -rs 'group_by([.lang, .stage])[] | (map(.ns_per_msg) | sort) as $v | "\(.[0].lang) \(.[0].stage) \(($v[($v | length - 1) / 2 | floor] + $v[$v | length / 2 | floor]) / 2) [\($v[0])..\($v[-1])]"' benchmarks/data/cost_model_m3_ultra.jsonl
```

`./scripts/summarize-bench.sh` prints the same values as the tables on this page. The raw rows are in
[cost_model_m3_ultra.jsonl](../benchmarks/data/cost_model_m3_ultra.jsonl), and the host, the
compilers and the settings are in
[cost_model_m3_ultra.meta.json](../benchmarks/data/cost_model_m3_ultra.meta.json).
