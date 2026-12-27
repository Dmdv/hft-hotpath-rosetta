// Seven-stage market-data pipeline: self-verification and cost model.
#include <array>
#include <chrono>
#include <cstdio>
#include <format>
#include <memory>
#include <span>
#include <string>
#include <string_view>

#include "book_ring.hpp"
#include "checks.hpp"
#include "hft_containers.hpp"
#include "simd_parser.hpp"

namespace hft {
namespace {

constexpr std::size_t kCostBatchMsgs = 384;
constexpr std::size_t kParityMsgs = 10'000;
constexpr std::size_t kLineCap = 512;

// State that outlives a batch: one book per symbol and the output ring.
struct Pipeline {
    std::array<FlatBook, kNumSymbols> books;
    std::unique_ptr<Ring> ring = std::make_unique_for_overwrite<Ring>();
};

// Collects newline offsets from `pos` on until the stream ends or the next block might not fit
// into `ends`. Returns the position to continue from.
HFT_INLINE std::size_t scan_newlines(const PaddedStream& s, std::size_t pos,
                                     InplaceVector<std::uint32_t, kLineCap>& ends) {
    const std::string_view bytes = s.bytes();
    while (pos < bytes.size() && ends.size() <= kLineCap - 64) {
        for (std::uint64_t w = eq_mask_64(bytes.data() + pos, '\n'); w != 0; w &= w - 1) {
            ends.push_unchecked(static_cast<std::uint32_t>(pos + std::countr_zero(w)));
        }
        pos += 64;
    }
    return pos;
}

// Calls f(start, end) for every newline-terminated frame.
template <class F>
HFT_INLINE void for_each_frame(const PaddedStream& s, F f) {
    std::size_t pos = 0, start = 0;
    while (pos < s.bytes().size()) {
        InplaceVector<std::uint32_t, kLineCap> ends;
        pos = scan_newlines(s, pos, ends);
        for (const std::size_t end : ends.view()) {
            f(start, end);
            start = end + 1;
        }
    }
}

HFT_INLINE std::uint64_t scan(Pipeline&, const PaddedStream& s) {
    std::uint64_t acc = kFnvBasis;
    for_each_frame(s, [&] [[gnu::always_inline]] (std::size_t, std::size_t end) {
        acc = fold(acc, end);
    });
    return acc;
}

enum class Depth { parse, book, microprice, ring };

// Runs the pipeline up to `D`. Every stage folds the whole message and then its own output, so no
// stage lets the compiler drop a part of the parsing that another stage pays for.
template <Depth D, bool Simd>
HFT_INLINE std::uint64_t run(Pipeline& p, const PaddedStream& s) {
    std::uint64_t acc = kFnvBasis;
    Ring& ring = *p.ring;
    for_each_frame(s, [&] [[gnu::always_inline]] (std::size_t start, std::size_t end) {
        const Frame frame = s.frame(start, end);
        const auto m = Simd ? parse_ticker_v2(frame) : parse_ticker_v1(frame);
        if (!m) [[unlikely]] {
            acc = fold(acc, kRejected);
            return;
        }
        acc = m->fold_into(acc);
        if constexpr (D == Depth::parse) return;
        FlatBook& book = p.books[m->symbol_id];
        book.apply(*m);
        if constexpr (D == Depth::book) {
            acc = fold(acc, book.best_bid_px());
            acc = fold(acc, book.best_ask_px());
            acc = fold(acc, book.best_bid_qty());
            acc = fold(acc, book.best_ask_qty());
        } else if constexpr (D == Depth::microprice) {
            acc = fold(acc, book.microprice());
        } else {
            BookEvent event{m->update_id, book.best_bid_px(), book.best_ask_px(),
                            book.microprice()};
            ring.try_push(event);
            acc = ring.try_pop(event) ? event.fold_into(acc) : fold(acc, kRejected);
        }
    });
    return acc;
}

}  // namespace

// Unmangled and never inlined, so that scripts/check-asm.sh inspects exactly the measured code.
#define HFT_STAGES(X)                                              \
    X(scan_newlines_v1, scan)                                      \
    X(parse_v1, run<Depth::parse, false>)                          \
    X(parse_v2, run<Depth::parse, true>)                           \
    X(parse_v2_book, run<Depth::book, true>)                       \
    X(parse_v2_book_microprice, run<Depth::microprice, true>)      \
    X(full_v2_book_microprice_ring, run<Depth::ring, true>)        \
    X(full_v1_book_microprice_ring, run<Depth::ring, false>)

#define HFT_DEFINE_STAGE(name, ...)                                                  \
    extern "C" [[gnu::noinline, gnu::used]] std::uint64_t stage_##name(              \
        Pipeline& p, const PaddedStream& s) {                                        \
        return __VA_ARGS__(p, s);                                                    \
    }
HFT_STAGES(HFT_DEFINE_STAGE)

namespace {

struct Stage {
    const char* name;
    std::uint64_t (*run)(Pipeline&, const PaddedStream&);
};

#define HFT_LIST_STAGE(name, ...) Stage{#name, stage_##name},
constexpr std::array<Stage, 7> kStages{HFT_STAGES(HFT_LIST_STAGE)};

struct Golden {
    std::string json;
    std::uint64_t depth;
};

// JSON object with message count, fixture hash and the seven stage checksums.
Golden golden(Checks& c, std::size_t n_msgs) {
    const PaddedStream s = generate_synthetic_stream(n_msgs);
    std::array<std::uint64_t, kStages.size()> sums;
    std::uint64_t depth = 0;
    std::string list;
    for (std::size_t i = 0; i < kStages.size(); ++i) {
        Pipeline p;
        sums[i] = kStages[i].run(p, s);
        c.check(kStages[i].run(p, s) == sums[i], "stage: second pass is identical");
        depth = kFnvBasis;
        for (const FlatBook& book : p.books) depth = book.fold_depth(depth);
        list += std::format(R"({}"{}":"{:#018x}")", i ? "," : "", kStages[i].name, sums[i]);
    }
    c.check(sums[1] == sums[2], "stage: parse_v1 equals parse_v2");
    c.check(sums[5] == sums[6], "stage: full_v2 equals full_v1");
    return {std::format(
                R"({{"msgs":{},"bytes":{},"fixture_hash":"{:#018x}","parity_checksum":{{{}}}}})",
                n_msgs, s.bytes().size(), fnv1a_64(s.bytes()), list),
            depth};
}

int verify() {
    Checks c;
    check_containers(c);
    const std::uint64_t ladder = check_book_ring(c);
    const std::uint64_t mutations = check_parser(c, generate_synthetic_stream(kParityMsgs));
    check_streams(c, [](const PaddedStream& s) {
        std::array<std::uint64_t, kStages.size()> sums;
        for (std::size_t i = 0; i < sums.size(); ++i) {
            Pipeline p;
            sums[i] = kStages[i].run(p, s);
        }
        return sums;
    });
    const Golden parity = golden(c, kParityMsgs);
    const Golden batch = golden(c, kCostBatchMsgs);
    const std::string line = std::format(
        R"({{"lang":"cpp26","verify":"{}","checks_passed":{},"checks_failed":{},"parity":{},)"
        R"("batch":{},"book_depth_checksum":"{:#018x}","crossed_book_checksum":"{:#018x}",)"
        R"("mutation_checksum":"{:#018x}"}})",
        c.failed == 0 ? "pass" : "fail", c.passed, c.failed, parity.json, batch.json, parity.depth,
        ladder, mutations);
    std::puts(line.c_str());
    return c.failed != 0;
}

struct BenchArgs {
    std::uint64_t runs = 1;
    std::uint64_t iters = 2'000;
    std::uint64_t warmup_ms = 40;
    bool json = false;
};

int bench(const BenchArgs& args) {
    using Clock = std::chrono::steady_clock;
    const PaddedStream s = generate_synthetic_stream(kCostBatchMsgs);
    Pipeline p;
    const std::uint64_t msgs = args.iters * kCostBatchMsgs;
    for (std::uint64_t run = 1; run <= args.runs; ++run) {
        for (const auto& [name, stage] : kStages) {
            const auto warmup_end = Clock::now() + std::chrono::milliseconds(args.warmup_ms);
            const std::uint64_t expected = stage(p, s);
            while (Clock::now() < warmup_end) opaque(p), stage(p, opaque(s));
            bool stable = true;
            const auto start = Clock::now();
            for (std::uint64_t i = 0; i < args.iters; ++i) {
                stable &= stage(opaque(p), opaque(s)) == expected;
            }
            const std::chrono::nanoseconds elapsed = Clock::now() - start;
            if (!stable) {
                std::fprintf(stderr, "FAIL %s: checksum changed between iterations\n", name);
                return 1;
            }
            const auto ns = static_cast<std::uint64_t>(elapsed.count());
            const double per_msg = static_cast<double>(ns) / static_cast<double>(msgs);
            const std::string line =
                args.json
                    ? std::format(
                          R"({{"lang":"cpp26","run":{},"stage":"{}","msgs":{},"elapsed_ns":{},)"
                          R"("ns_per_msg":{:.4f},"checksum":"{:#018x}"}})",
                          run, name, msgs, ns, per_msg, expected)
                    : std::format("cpp26 run {:>2}  {:<30} {:>8.3f} ns/msg", run, name, per_msg);
            std::puts(line.c_str());
        }
    }
    return 0;
}

std::optional<BenchArgs> parse_bench_args(std::span<char*> args) {
    BenchArgs parsed;
    for (std::size_t i = 0; i < args.size(); ++i) {
        const std::string_view flag = args[i];
        if (flag == "--json") {
            parsed.json = true;
            continue;
        }
        std::uint64_t* slot = flag == "--runs"        ? &parsed.runs
                              : flag == "--iters"     ? &parsed.iters
                              : flag == "--warmup-ms" ? &parsed.warmup_ms
                                                      : nullptr;
        if (slot == nullptr || ++i == args.size()) return std::nullopt;
        const auto value = parse_uint_v1(args[i]);
        if (!value) return std::nullopt;
        *slot = *value;
    }
    if (parsed.iters == 0) return std::nullopt;
    return parsed;
}

}  // namespace
}  // namespace hft

int main(int argc, char** argv) {
    const std::span<char*> args(argv, static_cast<std::size_t>(argc));
    const std::string_view mode = args.size() > 1 ? args[1] : "";
    if (mode == "--verify" && args.size() == 2) return hft::verify();
    if (mode == "--bench") {
        if (const auto parsed = hft::parse_bench_args(args.subspan(2))) return hft::bench(*parsed);
    }
    std::fputs("usage: --verify | --bench [--runs R] [--iters I] [--warmup-ms W] [--json]\n",
               stderr);
    return 2;
}
