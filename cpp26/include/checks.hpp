// Self-checks of all modules, and the functions that scripts/check-asm.sh disassembles.
//
// The three languages run the same list of checks, so their counts must be equal.
#pragma once

#include <cstdio>
#include <memory>
#include <numeric>
#include <string>
#include <thread>
#include <vector>

#include "book_ring.hpp"
#include "hft_containers.hpp"
#include "simd_parser.hpp"

// Unmangled and never inlined, so that scripts/check-asm.sh can find the function.
#define HFT_EXPORT extern "C" [[gnu::noinline, gnu::used]] inline

namespace hft {

// Counts checks and reports the ones that fail.
struct Checks {
    unsigned passed = 0;
    unsigned failed = 0;

    void check(bool ok, const char* what) {
        ++(ok ? passed : failed);
        if (!ok) std::fprintf(stderr, "FAIL %s\n", what);
    }
};

// Hides the pointer and the memory behind it from the optimizer.
template <class T>
HFT_INLINE T& opaque(T& object) {
    T* p = std::addressof(object);
    asm volatile("" : "+r"(p) : : "memory");
    return *p;
}

// Probes. check-asm.sh lists every call they make. None may leave the documented fallbacks.

HFT_EXPORT std::size_t probe_inplace_vec_init(std::uint64_t* out) {
    InplaceVector<std::uint64_t, 512> v;
    v.push(*out);
    const auto view = opaque(v).view();
    *out = std::accumulate(view.begin(), view.end(), std::uint64_t{0});
    return v.size();
}

HFT_EXPORT bool probe_parse_fixed9_v2(const char* p, std::size_t len, std::int64_t* out) {
    return store(*out, parse_fixed9_v2({p, len}));
}

HFT_EXPORT bool probe_parse_ticker_v2(const Frame* frame, TickerMsg* out) {
    return store(*out, parse_ticker_v2(*frame));
}

HFT_EXPORT void probe_book_apply(FlatBook& book, const TickerMsg& m) { book.apply(m); }

HFT_EXPORT bool probe_ring_push(Ring& ring, const BookEvent& event) { return ring.try_push(event); }

// Controls. check-asm.sh must reject each of them, which proves that its rules can fail.

HFT_EXPORT std::size_t control_zeroed_init(std::uint64_t* out) {
    std::array<std::uint64_t, 512> v{};
    v[0] = *out;
    *out = opaque(v)[0];
    return v.size();
}

HFT_EXPORT std::size_t control_heap_allocation(std::size_t n) {
    std::vector<std::uint64_t> v;
    v.reserve(n);
    opaque(v).push_back(1);
    return v.size();
}

HFT_EXPORT std::size_t control_indirect_call(std::size_t (*f)(std::size_t), std::size_t n) {
    return f(n) + 1;
}

inline void check_containers(Checks& c) {
    InplaceVector<std::uint32_t, 4> v;
    const auto holds = [&v](std::initializer_list<std::uint32_t> expected) {
        return std::ranges::equal(v.view(), expected);
    };
    c.check(!v.pop(), "inplace_vec: pop on empty fails");
    for (std::uint32_t i = 0; i < 4; ++i) c.check(v.push(i), "inplace_vec: push below capacity");
    c.check(!v.push(9), "inplace_vec: push at capacity fails");
    c.check(holds({0, 1, 2, 3}), "inplace_vec: contents");
    c.check(v.pop() == 3u && v.size() == 3, "inplace_vec: pop");
    c.check(v.push(7), "inplace_vec: push after pop");
    c.check(holds({0, 1, 2, 7}), "inplace_vec: slot reuse");
    v.clear();
    c.check(holds({}), "inplace_vec: clear");

    FixedHive<std::uint64_t, 64> h;
    for (std::size_t i = 0; i < 64; ++i) c.check(h.insert(100 + i) == i, "hive: fill in order");
    c.check(!h.insert(1), "hive: insert when full fails");
    for (const std::size_t slot : {41, 3, 17}) {
        c.check(h.erase(slot) == 100 + slot, "hive: erase");
        c.check(!h.erase(slot), "hive: double erase fails");
        c.check(!h.get(slot), "hive: erased slot is empty");
    }
    c.check(h.size() == 61, "hive: length after erase");
    bool stable = true;
    for (std::size_t s = 0; s < 64; ++s) {
        if (s != 41 && s != 3 && s != 17) stable &= h.get(s) && *h.get(s) == 100 + s;
    }
    c.check(stable, "hive: others stay put");
    c.check(h.insert(7) == 3u, "hive: lowest free slot is reused");
    c.check(!h.get(64), "hive: out-of-range handle");

    const auto token = std::make_shared<int>(0);
    {
        InplaceVector<std::shared_ptr<int>, 8> owners;
        FixedHive<std::shared_ptr<int>, 8> pool;
        for (int i = 0; i < 5; ++i) {
            owners.push(token);
            pool.insert(token);
        }
        owners.pop();
        pool.erase(2);
        c.check(token.use_count() == 1 + 4 + 4, "containers: live elements");
    }
    c.check(token.use_count() == 1, "containers: every element is destroyed once");

    std::uint64_t a = 5, b = 5;
    c.check(probe_inplace_vec_init(&a) == 1 && a == 5, "probe: init");
    c.check(control_zeroed_init(&b) == 512 && b == 5, "control: init");
    c.check(control_heap_allocation(4) == 1, "control: allocation");
    std::size_t (*next)(std::size_t) = [](std::size_t n) { return n + 1; };
    c.check(control_indirect_call(opaque(next), 1) == 3, "control: indirect call");
}

inline void check_masks(Checks& c) {
    std::array<char, 64 + 16> buf{};
    for (std::size_t offset = 0; offset < 16; ++offset) {
        bool ok = true;
        for (std::size_t bit = 0; bit < 64; ++bit) {
            buf[offset + bit] = '"';
            ok &= eq_mask_64(buf.data() + offset, '"') == std::uint64_t{1} << bit;
            buf[offset + bit] = 0;
        }
        c.check(ok, "eq_mask_64: single bit at every position");
    }
    SplitMix64 rng{kSeed};
    bool ok = true;
    for (int n = 0; n < 1'000; ++n) {
        std::array<char, 64> block;
        for (char& b : block) b = static_cast<char>('"' ^ (rng.next() & 0x81));
        ok &= eq_mask_64(block.data(), '"') == eq_mask_64_scalar(block.data(), '"');
    }
    c.check(ok, "eq_mask_64: equals the scalar reference");
}

inline void check_fixed9(Checks& c) {
    static constexpr std::pair<std::string_view, std::int64_t> accept[] = {
        {"0", 0}, {"7", 7'000'000'000}, {"0.00000001", 10}, {"0.000000001", 1},
        {"1.5", 1'500'000'000}, {"1.25", 1'250'000'000}, {"1.125", 1'125'000'000},
        {"1.0625", 1'062'500'000}, {"1.03125", 1'031'250'000}, {"1.015625", 1'015'625'000},
        {"1.0078125", 1'007'812'500}, {"1.00390625", 1'003'906'250},
        {"1.001953125", 1'001'953'125}, {"67420.12500000", 67'420'125'000'000},
        {"1234567.12345678", 1'234'567'123'456'780},
        {"12345678.12345678", 12'345'678'123'456'780}, {"000000001.10000000", 1'100'000'000},
        {"999999999.999999999", 999'999'999'999'999'999},
    };
    static constexpr std::string_view reject[] = {
        "", ".", ".5", "5.", "-1", "+1", " 1", "1 ", "1.2.3", "1e5", "1234567890",
        "1234567890.00000000", "1.0000000001", "1a.00000000", "12.0000000a", "1/.00000000",
        "1:.00000000", "1.0000000/", "1.0000000:", "\xB1.00000000",
    };
    for (const auto& [text, value] : accept) {
        std::int64_t v2 = -1;
        const bool ok = probe_parse_fixed9_v2(text.data(), text.size(), &v2);
        c.check(parse_fixed9_v1(text) == value && ok && v2 == value, "fixed9: accepted value");
    }
    for (const auto text : reject) {
        c.check(!parse_fixed9_v1(text) && !parse_fixed9_v2(text),
                "fixed9: malformed text is rejected");
    }
    SplitMix64 rng{kSeed};
    bool ok = true;
    for (std::size_t i = 0; i < 20'000; ++i) {
        const std::int64_t value = rng.next() % (kFixed9Scale * kPow10[i % 10]);
        const std::string shortest = format_fixed9(value, true);
        ok &= parse_fixed9_v1(shortest) == value && parse_fixed9_v2(shortest) == value;
        const std::int64_t rounded = value / 10 * 10;
        const std::string eight = format_fixed9(rounded, false);
        ok &= parse_fixed9_v1(eight) == rounded && parse_fixed9_v2(eight) == rounded;
    }
    c.check(ok, "fixed9: format and parse round trip");
}

inline std::string replace(std::string text, std::string_view from, std::string_view to) {
    return text.replace(text.find(from), from.size(), to);
}

// Parses `text` with both parsers; they must agree whatever the input is.
inline std::optional<TickerMsg> parse_both(Checks& c, std::string_view text) {
    const PaddedStream s(text);
    const Frame frame = s.frame(0, text.size());
    TickerMsg m;
    std::optional<TickerMsg> v2;
    if (probe_parse_ticker_v2(&frame, &m)) v2 = m;
    c.check(parse_ticker_v1(frame) == v2, "ticker: v1 and v2 agree");
    return v2;
}

inline void check_ticker(Checks& c) {
    std::array<std::string_view, 7> members{
        R"("u":10000001)",         R"("s":"SYM07")",          R"("b":"67420.12500000")",
        R"("B":"1.25000000")",     R"("a":"67420.37500000")", R"("A":"0.87500000")",
        R"("T":1700000000001)",
    };
    TickerMsg expected{10'000'001,         1'700'000'000'001, 67'420'125'000'000, 1'250'000'000,
                       67'420'375'000'000, 875'000'000,       7};
    std::string good;
    for (std::size_t turn = 0; turn < members.size(); ++turn) {
        std::string text = "{";
        for (const auto member : members) text.append(member).append(",");
        text.back() = '}';
        c.check(parse_both(c, text) == expected, "ticker: any key order");
        if (turn == 0) good = text;
        std::ranges::rotate(members, members.begin() + 1);
    }
    for (std::size_t cut = 0; cut < good.size(); ++cut) {
        // The next frame follows, so its quotes and digits are in the parse window.
        const PaddedStream s(good.substr(0, cut) + "\n" + good + "\n");
        const Frame frame = s.frame(0, cut);
        c.check(!parse_ticker_v1(frame) && !parse_ticker_v2(frame),
                "ticker: truncated frame is rejected");
    }
    static constexpr std::pair<std::string_view, std::string_view> malformed[] = {
        {"SYM07", "SYM16"},
        {"SYM07", "SYM7"},
        {"SYM07", "BTC07"},
        {R"("b")", R"("c")"},
        {R"("B")", R"("b")"},
        {"10000001", R"("10000001")"},
        {"10000001", ""},
        {R"("0.87500000")", "0.87500000"},
        {"1700000000001", "1700000000001234567"},
        {"1700000000001}", "1700000000001}}"},
        {R"(,"T":1700000000001)", ""},
        {"}", R"(,"T":1700000000001})"},
        {R"(,"a")", R"(, "a")"},
        {"67420.12500000", "-7420.12500000"},
    };
    for (const auto& [from, to] : malformed) {
        c.check(!parse_both(c, replace(good, from, to)), "ticker: malformed frame is rejected");
    }
    std::string wide = replace(good, "10000001", "123456789012345678");
    wide = replace(wide, "1700000000001", "123456789012345678");
    wide = replace(wide, "1.25000000", "123456789.123456789");
    expected.update_id = expected.ts_ms = 123'456'789'012'345'678;
    expected.bid_qty = 123'456'789'123'456'789;
    c.check(parse_both(c, wide) == expected, "ticker: frame above 128 bytes");
}

// Random edits of valid frames. Returns a checksum over every verdict, so that the three
// languages can prove they accept and reject exactly the same inputs.
inline std::uint64_t check_mutations(Checks& c, const std::vector<std::string_view>& frames) {
    static constexpr char alphabet[32] = "\"{}:,.0123456789usbBaATSYM-+ e\n";
    SplitMix64 rng{kSeed};
    std::uint64_t acc = kFnvBasis;
    unsigned accepted = 0;
    bool agree = true;
    for (std::size_t n = 0; n < 20'000; ++n) {
        std::string text(frames[n % 384]);
        for (std::uint64_t edits = 1 + rng.next() % 3; edits > 0; --edits) {
            const std::size_t at = rng.next() % text.size();
            const char byte = alphabet[rng.next() & 31];
            switch (rng.next() % 4) {
                case 0: text.erase(at, 1); break;
                case 1: text.insert(at, 1, byte); break;
                default: text[at] = byte;
            }
        }
        const std::size_t len = text.size();
        text += '\n';
        text += frames[(n + 1) % 384];
        const PaddedStream s(text);
        const auto v1 = parse_ticker_v1(s.frame(0, len));
        const auto v2 = parse_ticker_v2(s.frame(0, len));
        agree &= v1 == v2;
        accepted += v2.has_value();
        acc = v2 ? v2->fold_into(acc) : fold(acc, kRejected);
    }
    c.check(agree, "mutations: v1 and v2 agree on every input");
    c.check(accepted >= 1'000 && accepted < 19'000,
            "mutations: inputs are both accepted and rejected");
    return acc;
}

// Returns the checksum of the mutation test.
inline std::uint64_t check_parser(Checks& c, const PaddedStream& stream) {
    c.check(fnv1a_64("") == kFnvBasis, "fnv1a: empty input");
    c.check(fnv1a_64("foobar") == 0x8594'4171'F739'67E8, "fnv1a: published test vector");
    check_masks(c);
    check_fixed9(c);
    check_ticker(c);
    std::vector<std::string_view> frames;
    const std::string_view bytes = stream.bytes();
    bool fast = true;
    // PaddedStream guarantees that the last frame ends with a newline too.
    for (std::size_t start = 0, end; (end = bytes.find('\n', start)) != bytes.npos; start = end + 1) {
        const Frame frame = stream.frame(start, end);
        const auto msg = parse_ticker_fast(frame);
        fast &= msg && msg == parse_ticker_v1(frame);
        frames.push_back(frame.text());
    }
    c.check(fast, "ticker: the fast path takes every stream frame");
    return check_mutations(c, frames);
}

inline TickerMsg ticker(std::int64_t bid_px, std::int64_t bid_qty, std::int64_t ask_px,
                        std::int64_t ask_qty) {
    return {.bid_px = bid_px, .bid_qty = bid_qty, .ask_px = ask_px, .ask_qty = ask_qty};
}

inline std::uint64_t check_book(Checks& c) {
    FlatBook b;
    c.check(b.microprice() == 0, "book: empty book has no microprice");
    for (int i = 1; i <= 10; ++i) probe_book_apply(b, ticker(100 + i, i, 200 - i, 10 * i));
    const Side bids{110, 109, 108, 107, 106, 105, 104, 103};
    const Side asks{190, 191, 192, 193, 194, 195, 196, 197};
    c.check(b.bid_px == bids, "book: bids descend, ninth quote is gone");
    c.check(b.ask_px == asks, "book: asks ascend, ninth quote is gone");
    c.check(b.bid_qty == Side{10, 9, 8, 7, 6, 5, 4, 3}, "book: bid quantities");
    c.check(b.ask_qty == Side{100, 90, 80, 70, 60, 50, 40, 30}, "book: ask quantities");

    b.apply(ticker(110, 77, 190, 88));
    c.check(b.bid_px == bids && b.ask_px == asks, "book: same price");
    c.check(b.bid_qty[0] == 77 && b.bid_qty[1] == 9, "book: quantity is replaced");

    b.apply(ticker(107, 5, 193, 6));
    c.check(b.bid_px == Side{107, 106, 105, 104, 103, kNoBid, kNoBid, kNoBid},
            "book: better bids are stale");
    c.check(b.ask_px == Side{193, 194, 195, 196, 197, kNoAsk, kNoAsk, kNoAsk},
            "book: better asks are stale");

    b.apply(ticker(107, 0, 194, 0));
    c.check(b.best_bid_px() == 106, "book: quantity 0 removes the bid");
    c.check(b.best_ask_px() == 195, "book: quantity 0 removes the ask");
    b.apply(ticker(1, 0, 1'000, 0));
    c.check(b.bid_qty == Side{}, "book: all bids removed");
    c.check(b.ask_qty == Side{}, "book: all asks removed");
    c.check(b.microprice() == 0, "book: emptied book has no microprice");

    // Reference model: a sorted list with the same rule, written without the window trick. Both
    // sides draw from the same prices, so about half of the tickers are crossed.
    struct Level {
        std::int64_t px, qty;
        bool operator==(const Level&) const = default;
    };
    SplitMix64 rng{kSeed};
    const auto draw = [&rng](std::uint64_t n) { return std::int64_t(rng.next() % n); };
    std::vector<Level> bid_model, ask_model;
    b = FlatBook{};
    std::uint64_t acc = kFnvBasis;
    unsigned crossed = 0;
    bool ok = true;
    for (int n = 0; n < 20'000; ++n) {
        // Braced initializers are evaluated left to right, function arguments are not.
        const TickerMsg m{.bid_px = 1 + draw(40), .bid_qty = draw(5),
                          .ask_px = 1 + draw(40), .ask_qty = draw(5)};
        crossed += m.bid_px >= m.ask_px;
        b.apply(m);
        std::erase_if(bid_model, [&m](const Level& level) { return level.px >= m.bid_px; });
        std::erase_if(ask_model, [&m](const Level& level) { return level.px <= m.ask_px; });
        if (m.bid_qty > 0) bid_model.insert(bid_model.begin(), {m.bid_px, m.bid_qty});
        if (m.ask_qty > 0) ask_model.insert(ask_model.begin(), {m.ask_px, m.ask_qty});
        if (bid_model.size() > kLevels) bid_model.resize(kLevels);
        if (ask_model.size() > kLevels) ask_model.resize(kLevels);
        for (std::size_t i = 0; i < kLevels; ++i) {
            const Level bid = i < bid_model.size() ? bid_model[i] : Level{kNoBid, 0};
            const Level ask = i < ask_model.size() ? ask_model[i] : Level{kNoAsk, 0};
            ok &= bid == Level{b.bid_px[i], b.bid_qty[i]} && ask == Level{b.ask_px[i], b.ask_qty[i]};
        }
        acc = fold(b.fold_depth(acc), b.microprice());
    }
    c.check(ok, "book: equals the reference model");
    c.check(crossed >= 5'000 && crossed < 15'000, "book: crossed and uncrossed tickers were drawn");
    return acc;
}

inline void check_microprice(Checks& c) {
    constexpr std::int64_t max = 999'999'999'999'999'999;
    for (const auto& [bid_px, bid_qty, ask_px, ask_qty, expected] :
         std::initializer_list<std::array<std::int64_t, 5>>{{100, 0, 200, 0, 0},
                                                            {100, -5, 200, 5, 0},
                                                            {100, 1, 200, 1, 150},
                                                            {100, 3, 200, 1, 175},
                                                            {100, 1, 200, 2, 133},
                                                            {100, 0, 200, 5, 100},
                                                            {max - 2, max, max, max, max - 1}}) {
        c.check(compute_microprice(bid_px, bid_qty, ask_px, ask_qty) == expected,
                "microprice: expected value");
    }
    SplitMix64 rng{kSeed};
    bool ok = true;
    for (int n = 0; n < 20'000; ++n) {
        // Magnitudes from 1 to 63 bits, so both the 64-bit and the 128-bit path run.
        std::array<std::int64_t, 4> v;
        for (auto& x : v) {
            const std::uint64_t shift = 1 + rng.next() % 63;
            x = static_cast<std::int64_t>(rng.next() >> shift);
        }
        const auto [bid_px, ask_px, bid_qty, ask_qty] = v;
        ok &= compute_microprice(bid_px, bid_qty, ask_px, ask_qty) ==
              microprice_i128(bid_px, bid_qty, ask_px, ask_qty);
    }
    c.check(ok, "microprice: equals the 128-bit definition");
}

inline void check_ring(Checks& c) {
    const auto event = [](std::uint64_t i) {
        const auto n = static_cast<std::int64_t>(i);
        return BookEvent{i, n * 3, n * 5, ~n};
    };
    const auto ring = std::make_unique_for_overwrite<Ring>();
    BookEvent got;
    const auto pops = [&](std::uint64_t i) { return ring->try_pop(got) && got == event(i); };
    c.check(!ring->try_pop(got), "ring: pop on empty fails");
    bool ok = true;
    for (std::uint64_t lap = 0; lap < 3; ++lap) {
        // Start every lap off the slot boundary, so the fill wraps around.
        for (std::uint64_t i = 0; i < 1'000 * lap; ++i) ok &= ring->try_push(event(i)) && pops(i);
        for (std::uint64_t i = 0; i < 65'536; ++i) ok &= probe_ring_push(*ring, event(i));
        ok &= !ring->try_push(event(0));
        for (std::uint64_t i = 0; i < 65'536; ++i) ok &= pops(i);
        ok &= !ring->try_pop(got);
    }
    c.check(ok, "ring: fill, reject, drain and wrap around");

    constexpr std::uint64_t events = 1'000'000;
    std::thread producer([&] {
        for (std::uint64_t i = 0; i < events; ++i) {
            while (!ring->try_push(event(i))) std::this_thread::yield();
        }
    });
    // Drains everything even after a mismatch, so the producer can always finish.
    bool ordered = true;
    for (std::uint64_t i = 0; i < events; ++i) {
        while (!ring->try_pop(got)) std::this_thread::yield();
        ordered &= got == event(i);
    }
    producer.join();
    c.check(ordered, "ring: two threads, one million events in order");
}

// Returns the checksum of the random ladder updates.
inline std::uint64_t check_book_ring(Checks& c) {
    const std::uint64_t ladder = check_book(c);
    check_microprice(c);
    check_ring(c);
    return ladder;
}

// A stream without its final newline gives the same frames as the complete one, in every stage.
// `stages` runs all of them and returns their checksums.
template <class F>
void check_streams(Checks& c, F stages) {
    using Sums = std::array<std::uint64_t, 7>;
    const PaddedStream full = generate_synthetic_stream(3);
    const std::string_view bytes = full.bytes();
    const PaddedStream cut(bytes.substr(0, bytes.size() - 1));
    c.check(cut.bytes() == bytes, "stream: a missing newline is added");
    const Sums a = stages(cut), b = stages(full);
    for (std::size_t i = 0; i < a.size(); ++i) {
        c.check(a[i] == b[i], "stream: the last frame is not lost");
    }
    const PaddedStream empty("");
    c.check(empty.bytes().empty(), "stream: empty stays empty");
    Sums none;
    none.fill(kFnvBasis);
    c.check(stages(empty) == none, "stream: an empty stream has no frames");
    const Sums blank = stages(PaddedStream("\n"));
    const bool rejected = std::all_of(blank.begin() + 1, blank.end(), [](std::uint64_t sum) {
        return sum == fold(kFnvBasis, kRejected);
    });
    c.check(rejected, "stream: an empty line is one rejected frame");
}

}  // namespace hft
