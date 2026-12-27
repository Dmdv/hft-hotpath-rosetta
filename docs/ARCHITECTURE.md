# Architecture

> [!IMPORTANT]
> **This is a curated public showcase, not a trading system.** It demonstrates the hot-path patterns
> used in a larger private multi-language market-data gateway (`hft-rosetta-gateway`), rewritten from
> scratch for publication.
>
> **What stays private:** the production daemon, the live exchange, TLS and WebSocket connectors,
> the alpha and portfolio-risk models, the custom engine and its write-ahead log, the PnL and
> backtest reports, and the deployment configuration. All market data here is synthetic.

## Pipeline

```mermaid
flowchart LR
    feed["Padded synthetic stream"] --> scan["1. Newline scan (SIMD)"]
    scan --> v2["2. Parser v2 (fixed layout, SIMD and SWAR)"]
    scan --> v1["Parser v1 (scalar)"]
    v2 -. "unexpected layout" .-> v1
    v2 --> book["3. Top-8 quote ladder per symbol"]
    v1 --> book
    book --> micro["4. Integer microprice"]
    micro --> ring["5. SPSC ring"]
    ring --> sum["Checksum"]
```

The benchmark runs this pipeline to seven different depths. Every stage folds its results into a
64-bit FNV-1a-style chain: one FNV-1a step per 64-bit word instead of per byte. From `parse_v1` on,
each stage folds all seven message fields first and then its own output. No stage can therefore skip
a part of the parsing that another stage pays for, and the stages build on each other.

| Stage | Work | Folded per message |
| :--- | :--- | :--- |
| `scan_newlines_v1` [^scan] | Newline offsets into an inplace vector | Frame end offset |
| `parse_v1` | Scan and scalar parser | 7 message fields |
| `parse_v2` | Scan and fixed-layout parser | 7 message fields |
| `parse_v2_book` | The above and the ladder update | 7 fields, best price and quantity of both sides |
| `parse_v2_book_microprice` | The above and the microprice | 7 fields, microprice |
| `full_v2_book_microprice_ring` | The above and one ring push and pop | 7 fields, 4 event fields |
| `full_v1_book_microprice_ring` | The same pipeline with the scalar parser | 7 fields, 4 event fields |

[^scan]: `_v1` is the version of the scan here. It is not scalar: both parsers use this SIMD scan.

Both parsers get their frames from the same newline scan, so `v1` against `v2` compares parsing and
nothing else.

## Files

The three implementations have the same parts, so they can be read side by side.

| Part | Zig | C++26 | Rust |
| :--- | :--- | :--- | :--- |
| Containers | `containers.zig` | `hft_containers.hpp` | `containers.rs` |
| Feed, masks, parsers | `simd.zig`, `parser.zig` | `simd_parser.hpp` | `simd_parser.rs` |
| Ladder, microprice, ring | `book_ring.zig` | `book_ring.hpp` | `book_ring.rs` |
| Stages, benchmark, command line | `main.zig` | `main.cpp` | `main.rs` |
| Self-checks, probes, controls | `checks.zig` | `checks.hpp` | `checks.rs` |

| Pattern | Zig | C++26 | Rust |
| :--- | :--- | :--- | :--- |
| 64-byte SIMD mask | [`eqMask64`](../zig/src/simd.zig#L21) | [`eq_mask_64`](../cpp26/include/simd_parser.hpp#L191) | [`eq_mask_64`](../rust/src/simd_parser.rs#L195) |
| Quote iterator | [`QuoteIter`](../zig/src/simd.zig#L50) | [`QuoteIter`](../cpp26/include/simd_parser.hpp#L216) | [`QuoteIter`](../rust/src/simd_parser.rs#L250) |
| One-branch schema check | [`parseTickerFast`](../zig/src/parser.zig#L321) | [`parse_ticker_fast`](../cpp26/include/simd_parser.hpp#L406) | [`parse_ticker_fast`](../rust/src/simd_parser.rs#L468) |
| SWAR fixed-point number | [`parseFixed9V2`](../zig/src/parser.zig#L239) | [`parse_fixed9_v2`](../cpp26/include/simd_parser.hpp#L306) | [`parse_fixed9_v2`](../rust/src/simd_parser.rs#L352) |
| Scalar baseline | [`parseTickerV1`](../zig/src/parser.zig#L269) | [`parse_ticker_v1`](../cpp26/include/simd_parser.hpp#L342) | [`parse_ticker_v1`](../rust/src/simd_parser.rs#L410) |
| Vector without `memset` | [`InplaceVec`](../zig/src/containers.zig#L27) | [`InplaceVector`](../cpp26/include/hft_containers.hpp#L19) | [`InplaceVec`](../rust/src/containers.rs#L6) |
| Stable-slot pool | [`FixedHive`](../zig/src/containers.zig#L68) | [`FixedHive`](../cpp26/include/hft_containers.hpp#L73) | [`FixedHive`](../rust/src/containers.rs#L74) |
| Top-8 quote ladder | [`FlatBook`](../zig/src/book_ring.zig#L19) | [`FlatBook`](../cpp26/include/book_ring.hpp#L72) | [`FlatBook`](../rust/src/book_ring.rs#L19) |
| Integer microprice | [`computeMicroprice`](../zig/src/book_ring.zig#L86) | [`compute_microprice`](../cpp26/include/book_ring.hpp#L57) | [`compute_microprice`](../rust/src/book_ring.rs#L111) |
| SPSC ring | [`SpscRing`](../zig/src/book_ring.zig#L135) | [`SpscRing`](../cpp26/include/book_ring.hpp#L139) | [`SpscRing`](../rust/src/book_ring.rs#L174) |
| Pipeline stages | [`run`](../zig/src/main.zig#L49) | [`run`](../cpp26/src/main.cpp#L70) | [`run`](../rust/src/main.rs#L79) |

The [prior art](../README.md#prior-art) for these patterns is listed in the README.

## Data contract

One frame per line, compact JSON, keys in this order:

```json
{"u":10000001,"s":"SYM00","b":"67420.12500000","B":"1.25000000","a":"67420.37500000","A":"0.87500000","T":1700000000001}
```

- `u` is the update id, `s` the symbol, `b` and `B` the bid price and quantity, `a` and `A` the ask
  price and quantity, `T` the time in milliseconds.
- Prices and quantities are `Fixed9`: signed 64-bit integers in units of 10^-9. The text has 1 to 9
  integer digits and optionally a dot with 1 to 9 fractional digits. Signs, spaces, exponents and
  empty parts are rejected.
- `u` and `T` have 1 to 18 digits.
- `parse_v1` accepts the seven keys in any order, each exactly once, and nothing else. It defines
  what a valid frame is; `parse_v2` must return the same result for every input.
- Every frame ends with a newline. `PaddedStream` adds the last one if the input lacks it, so the
  final frame is neither lost nor read past its end.

The generator is a SplitMix64 sequence with a fixed seed. 15 of 16 frames print exactly 8 decimals.
Every 16th frame prints the shortest form, with 0 to 9 decimals, and takes the scalar number path.

## The patterns and their invariants

### Padding instead of end-of-buffer checks

The stream sits between 64 zero bytes in front and 192 zero bytes behind. A frame starts inside the
stream, so 192 bytes are always readable from a frame start: two 64-byte SIMD blocks and the 8-byte
loads that start at or before offset 143. The fast path needs no bounds check for a load, whatever
the frame contains. The front pad makes the byte before an empty first frame readable.

### 64-byte masks

`eq_mask_64` compares 64 bytes with one byte and returns a 64-bit mask.

- **AVX2:** two `vpcmpeqb` and two `vpmovmskb`.
- **NEON** has no `movemask`. Four `cmeq` results are masked with the weights 1, 2, 4 .. 128 and
  added pairwise by four `addp`, which packs 64 comparisons into 64 bits.

LLVM can undo the NEON version. The weighted lanes share no bits, so an add equals an `or`. When
the pairwise add is visible to LLVM as shuffles and an add, as in Zig vector code (LLVM 22.1.8) or
earlier Rust releases (1.96 / LLVM 22.1.2), it becomes `uzp1`, `uzp2` and `orr`: three instructions
for one. Zig therefore emits `addp` through one line of inline assembly. Both C++ (Clang 23.1.7) and
Rust 1.101 (LLVM 23.1.8) now lower `vpaddq_u8` directly to `addp.16b`, so Rust uses zero inline
assembly; C++'s one line of assembly is an empty optimizer barrier in the benchmark loop.

### One branch for the whole schema

`QuoteIter` walks the quote mask: count trailing zeros for the position, `w &= w - 1` for the next
one. The parser compares the text between the values with the expected text, eight bytes at a time,
and collects every difference with `diff |= a ^ b`. One branch on `diff` then accepts or rejects the
layout.

Why the value spans are safe after that branch:

1. The iterator returns 128 when it runs out of quotes. The last closing quote must be below 128, so
   all quotes before it are real and strictly ascending.
2. Each closing quote starts a separator such as `","B":"`, which contains the next three quotes. If
   the separator matches, the following value starts after it and ends at or after its start.
3. Every byte of the frame is now either part of matched text or part of a value, and each value
   parser accepts only digits and one dot. A truncated frame would need a newline inside one of
   them, so quotes of the next frame cannot leak in.

If anything differs, `parse_v2` calls the scalar parser and returns its verdict. Reordered keys are
slower, not wrong.

### SWAR numbers

Eight ASCII digits fit one 64-bit register. A range check validates all eight at once, and three
multiply-shift steps turn them into an integer. A price takes this path when it has 8 decimals and 1
to 7 integer digits; every other shape goes to the scalar parser.

### Containers without `memset`

`InplaceVec` keeps its elements inline and writes only its length on creation: `undefined` in Zig, a
union in C++, `MaybeUninit` in Rust. `check-asm.sh` proves the property. It is not where the
benchmark gets its speed: the newline scan creates one vector for the whole batch of 384 messages.
The pattern matters most when a vector is created for every message.

`FixedHive` is a pool of up to 64 objects with a 64-bit free mask. Insert and erase are O(1), and an
element never moves while it lives. It is part of the showcase but not of the measured pipeline.

Both destroy their elements exactly once in C++ and Rust. Zig has no destructors, so its containers
reject any element type with a `deinit` at compile time.

### Top-8 quote ladder

This is not market depth. A book ticker states only the best price of each side. `FlatBook` keeps
that price on top and, below it, the earlier best quotes that newer ones have not crossed, with their
old quantities. It holds eight slots per side in four arrays of 64-bit values: 256 bytes, aligned to
128.

Quotes at the new price or better are stale. The update counts them, places the new quote in front of
the rest and copies an 8-wide window, all without a data-dependent branch. A quantity of 0 removes
the quote. The two sides are independent, so a crossed ticker is stored as it is.

The measured stages read slot 0 only. `book_depth_checksum` compares all slots of all symbols across
the languages, and `crossed_book_checksum` does the same for 20,000 random updates of which about
half are crossed.

### Microprice with one 64-bit division

The definition is `(bid_px * ask_qty + ask_px * bid_qty) / (bid_qty + ask_qty)`. It needs 128 bits,
and a 128-bit division is a library call. For an ordinary quote the same value is
`bid_px + spread * bid_qty / (bid_qty + ask_qty)`, and the product fits 64 bits. The code checks
that, and falls back to the 128-bit definition otherwise.

### SPSC ring

| Offset | Content | Written by |
| ---: | :--- | :--- |
| 0 | `write_idx`, `cached_read` | Producer |
| 128 | `read_idx`, `cached_write` | Consumer |
| 256 | 65,536 slots of 32 bytes | Producer |

The two sides sit on different 128-byte lines, checked at compile time in all three languages. 128
bytes is the cache line of Apple silicon and the pair of lines that the adjacent-line prefetcher of
many x86 cores fetches. Each side keeps a cached copy of the other index and reads the shared one
only when the ring looks full or empty.

A side publishes its index with a release store, and the other side reads it with an acquire load.
On arm64 the store follows a full barrier (`dmb ish`): a release fence in C++ and Rust, and one line
of assembly in Zig, which has no fence builtin. On x86_64 the fence compiles to nothing.

The memory model does not require the barrier. It is there because the two-thread check of the
version without it failed on GitHub's hosted arm64 runners (virtual machines on Neoverse N2 and V3)
for a reason that has not been found, and has not failed with it. Apple M3 and x86_64 did not show
the effect.

The contract is one producer thread and one consumer thread. In Rust the borrow checker enforces it:
`split` borrows the ring exclusively and returns one handle for each side. In C++ and Zig it is a
documented precondition.

## Evidence from the machine code

`scripts/check-asm.sh` disassembles the three release binaries. The stages and probes are exported
and never inlined, so it inspects the functions that the benchmark calls. It lists every call, tail
call and branch that leaves a function, and compares the list with the documented one. The list must
match in both directions.

| Claim | Check | Control that the check must reject |
| :--- | :--- | :--- |
| No library call, allocation, panic, indirect call or system call in the scan, the `v2` stages and the probes | They leave their code only for `scalar_uint`, `scalar_fixed9`, `scalar_ticker` and `microprice_i128` | `control_zeroed_init`, `control_heap_allocation`, `control_indirect_call`, in Rust also `control_bounds_check` |
| The quote and newline masks use SIMD | Exact instruction counts per stage | |
| The `v2` stages do equal work | Each converts twelve groups of up to eight digits: two for each of the six numbers | |
| No zeroing of inplace storage | `probe_inplace_vec_init` calls nothing and has no inline fill | `control_zeroed_init` zeroes the same 4 KiB |
| Arm64 ring publish executes the full barrier | 1 `dmb ish` in `probe_ring_push`, 2 in `stage_full_v2_*` and `stage_full_v1_*` | |

The Rust 1.101 build also uses per-function `#[optimize(size)]` on the four out-of-line cold
fallbacks (`scalar_uint`, `scalar_fixed9`, `scalar_ticker`, `microprice_i128` — shrinking
`scalar_fixed9` from 62 to 58 arm64 instructions without touching the measured `v1` parser),
`#[optimize(speed)]` on the exported stages and probes, and `trim-paths = "object"` in
`rust/Cargo.toml` so that rustc writes no absolute host path into the code it emits (on macOS the
linker still records object-file paths in the executable debug map because the profile keeps
`strip = "none"`).

The counts in `stage_full_v2_book_microprice_ring` of the arm64 binaries:

| Function `stage_full_v2_book_microprice_ring` | Zig | C++26 | Rust |
| :--- | ---: | ---: | ---: |
| `cmeq` on 16 bytes | 12 | 12 | 12 |
| `addp` on 16 bytes | 12 | 12 | 12 |

On AVX2 the script requires 6 `vpcmpeqb` and 6 `vpmovmskb` in the same stage. The out-of-line
fallbacks are separate functions. They keep their checks and are not covered by these claims.
