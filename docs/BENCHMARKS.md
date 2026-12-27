# Benchmarks

These numbers describe the synthetic feed and the public code in this repository. They are not
measurements of the private gateway.

## Results

Nanoseconds per message, median [min..max] of 12 runs. Lower is better.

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

`scan_newlines_v1` is the SIMD scan that both parsers use; `_v1` is its version, not "scalar".

What the tables show:

- `v2` beats `v1` in every language: 2.77x to 3.03x for parsing, 2.28x to 2.48x for the whole
  pipeline. The gain is that of the fixed layout, the quote mask, the single schema branch and the
  SWAR numbers together, over a scalar parser that accepts any key order. Their shares are not
  measured separately.
- In the four `v2` rows the medians of the three languages are 0.40 to 2.63 ns apart, and the ranges
  overlap in every row. The data does not rank the languages.
- Two of the twelve C++ starts, in rounds 3 and 5, were slower in most stages and set the high C++
  maxima. They are kept. The `v2` ranges overlap without them too.
- In the two `v1` rows the medians are 6.34 and 8.67 ns apart, and the ranges overlap as well. The
  cause has not been isolated. These rows also depend on the build: an earlier pre-release build
  with the same scalar parser source measured a 111.76 ns Rust `parse_v1` median.

## Setup

| | |
| :--- | :--- |
| Host | Apple M3 Ultra, 32 logical CPUs (24 performance, 8 efficiency), macOS 27.2.1 |
| Date | 2026-12-26 |
| Source revision | `v0.1.0` (measured immediately before the `v0.1.0` squash; only C++/Rust `publish` later changed from relaxed to release store after `dmb ish` for ThreadSanitizer, matching Zig) |
| Zig | 0.17.1 (LLVM 22.1.8) |
| C++26 | Homebrew clang version 23.1.7 |
| Rust | rustc 1.96.0 (ac68faa20 2026-05-25) (LLVM 22.1.2) |
| Batch | 384 messages, 46540 bytes, FNV-1a `0xe391d17c9dbf21be` |
| Load | Shared host: 80% to 93% of the CPUs idle before each start (not observed during a run) |

Flags: `-Doptimize=ReleaseFast` for Zig, `-std=c++26 -O3 -mcpu=native -flto` for C++, and
`opt-level = 3`, `lto = "fat"`, `codegen-units = 1`, `panic = "abort"`, `target-cpu=native` for Rust.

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
