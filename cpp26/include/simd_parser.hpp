// Synthetic feed generator, 64-byte SIMD masks, and the scalar (v1) and SIMD/SWAR (v2) parsers.
#pragma once

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <cstring>
#include <format>
#include <optional>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#if defined(__aarch64__)
#include <arm_neon.h>
#elif defined(__AVX2__)
#include <immintrin.h>
#endif

#include "hft_containers.hpp"

namespace hft {

static_assert(std::endian::native == std::endian::little);

// Zero bytes in front of the stream, so the byte before any frame is readable.
inline constexpr std::size_t kPadFront = 64;
// Bytes readable from every frame start: two 64-byte blocks plus slack for word loads.
inline constexpr std::size_t kParseWindow = 192;
inline constexpr std::size_t kNumSymbols = 16;
inline constexpr std::int64_t kFixed9Scale = 1'000'000'000;
inline constexpr std::uint64_t kSeed = 0x524F'5345'5454'4131;
// Folded instead of a message when a frame is rejected.
inline constexpr std::uint64_t kRejected = ~std::uint64_t{0};

inline constexpr auto kPow10 = [] {
    std::array<std::int64_t, 10> t{1};
    for (std::size_t i = 1; i < t.size(); ++i) t[i] = t[i - 1] * 10;
    return t;
}();

inline constexpr std::uint64_t kFnvBasis = 0xCBF2'9CE4'8422'2325;
inline constexpr std::uint64_t kFnvPrime = 0x0000'0100'0000'01B3;

// One FNV-1a step, but over a 64-bit word instead of a byte. Every stage checksum is a chain of
// these.
HFT_INLINE constexpr std::uint64_t fold(std::uint64_t acc, std::uint64_t value) {
    return (acc ^ value) * kFnvPrime;
}

constexpr std::uint64_t fnv1a_64(std::string_view bytes) {
    std::uint64_t h = kFnvBasis;
    for (const char b : bytes) h = fold(h, static_cast<unsigned char>(b));
    return h;
}

struct SplitMix64 {
    std::uint64_t state;

    constexpr std::uint64_t next() {
        state += 0x9E37'79B9'7F4A'7C15;
        std::uint64_t z = state;
        z = (z ^ (z >> 30)) * 0xBF58'476D'1CE4'E5B9;
        z = (z ^ (z >> 27)) * 0x94D0'49BB'1331'11EB;
        return z ^ (z >> 31);
    }
};

struct TickerMsg {
    std::uint64_t update_id = 0;
    std::uint64_t ts_ms = 0;
    std::int64_t bid_px = 0;
    std::int64_t bid_qty = 0;
    std::int64_t ask_px = 0;
    std::int64_t ask_qty = 0;
    std::uint16_t symbol_id = 0;

    bool operator==(const TickerMsg&) const = default;

    HFT_INLINE std::uint64_t fold_into(std::uint64_t acc) const {
        acc = fold(acc, update_id);
        acc = fold(acc, symbol_id);
        acc = fold(acc, bid_px);
        acc = fold(acc, bid_qty);
        acc = fold(acc, ask_px);
        acc = fold(acc, ask_qty);
        return fold(acc, ts_ms);
    }
};
static_assert(sizeof(TickerMsg) == 56);

// One frame without its newline. Only PaddedStream creates it, which guarantees that
// [ptr - 1, ptr + kParseWindow) is readable whatever the frame contains.
class Frame {
public:
    HFT_INLINE const char* ptr() const { return ptr_; }
    HFT_INLINE std::size_t size() const { return len_; }
    HFT_INLINE std::string_view text() const { return {ptr_, len_}; }

private:
    friend class PaddedStream;
    HFT_INLINE Frame(const char* ptr, std::size_t len) : ptr_(ptr), len_(len) {}

    const char* ptr_;
    std::size_t len_;
};

// Newline-terminated frames between kPadFront and kParseWindow zero bytes.
class PaddedStream {
public:
    // Copies `bytes` between the pads. A missing newline at the end is added, so a stream that is
    // not empty always ends with a complete frame.
    explicit PaddedStream(std::string_view bytes) {
        const bool complete = bytes.empty() || bytes.ends_with('\n');
        buf_.reserve(kPadFront + bytes.size() + 1 + kParseWindow);
        buf_.resize(kPadFront);
        buf_.insert(buf_.end(), bytes.begin(), bytes.end());
        if (!complete) buf_.push_back('\n');
        buf_.resize(buf_.size() + kParseWindow);
    }

    HFT_INLINE std::string_view bytes() const {
        return {buf_.data() + kPadFront, buf_.size() - kPadFront - kParseWindow};
    }

    // Precondition: start <= end <= bytes().size().
    HFT_INLINE Frame frame(std::size_t start, std::size_t end) const {
        return {bytes().data() + start, end - start};
    }

private:
    std::vector<char> buf_;
};

// `value` with exactly 8 decimals, or in its shortest form.
inline std::string format_fixed9(std::uint64_t value, bool shortest) {
    const std::uint64_t whole = value / 1'000'000'000, frac = value % 1'000'000'000;
    if (!shortest) return std::format("{}.{:08}", whole, frac / 10);
    std::string text = std::format("{}.{:09}", whole, frac);
    text.erase(text.find_last_not_of('0') + 1);
    if (text.back() == '.') text.pop_back();
    return text;
}

// Deterministic book-ticker feed. Every 16th frame prints its decimals in shortest form.
inline PaddedStream generate_synthetic_stream(std::size_t n_msgs) {
    SplitMix64 rng{kSeed};
    std::string out;
    for (std::uint64_t i = 0; i < n_msgs; ++i) {
        const std::uint64_t sym = rng.next() & 0x0F;
        const std::uint64_t base = 100 + sym * 4'200 + rng.next() % 500;
        std::uint64_t bid = base * 1'000'000'000 + rng.next() % 100'000'000 * 10;
        const std::uint64_t spread = 1 + rng.next() % 25;
        std::array<std::uint64_t, 2> qty;
        for (auto& q : qty) {
            q = rng.next() % 50 * 1'000'000'000;
            q += (1 + rng.next() % 99'999'999) * 10;
        }
        std::uint64_t tick = 1'000'000;
        const bool shortest = i % 16 == 15;
        if (shortest) {
            const std::uint64_t r = rng.next();
            const auto step = static_cast<std::uint64_t>(kPow10[r % 9]);
            const std::uint64_t ninth = (r >> 32) % 10;
            bid = (bid + ninth) / step * step;
            for (auto& q : qty) q = std::max((q + ninth) / step * step, step);
            tick = std::max(tick, step);
        }
        out += std::format(
            R"({{"u":{},"s":"SYM{:02}","b":"{}","B":"{}","a":"{}","A":"{}","T":{}}})"
            "\n",
            10'000'000 + i, sym, format_fixed9(bid, shortest), format_fixed9(qty[0], shortest),
            format_fixed9(bid + spread * tick, shortest), format_fixed9(qty[1], shortest),
            1'700'000'000'000 + i * 3);
    }
    return PaddedStream(out);
}

// Portable reference for the SIMD versions.
inline std::uint64_t eq_mask_64_scalar(const char* p, char needle) {
    std::uint64_t mask = 0;
    for (unsigned i = 0; i < 64; ++i) mask |= std::uint64_t{p[i] == needle} << i;
    return mask;
}

// Bit i of the result is set when byte i of the block equals `needle`.
// Precondition: [p, p + 64) is readable.
HFT_INLINE std::uint64_t eq_mask_64(const char* p, char needle) {
#if defined(__aarch64__)
    static constexpr std::uint8_t weights[16] = {1, 2, 4, 8, 16, 32, 64, 128,
                                                 1, 2, 4, 8, 16, 32, 64, 128};
    const uint8x16_t n = vdupq_n_u8(static_cast<std::uint8_t>(needle)), w = vld1q_u8(weights);
    const auto lane = [&] [[gnu::always_inline]] (std::size_t at) {
        const auto* block = reinterpret_cast<const std::uint8_t*>(p + at);
        return vandq_u8(vceqq_u8(vld1q_u8(block), n), w);
    };
    const uint8x16_t abcd = vpaddq_u8(vpaddq_u8(lane(0), lane(16)), vpaddq_u8(lane(32), lane(48)));
    return vgetq_lane_u64(vreinterpretq_u64_u8(vpaddq_u8(abcd, abcd)), 0);
#elif defined(__AVX2__)
    const __m256i n = _mm256_set1_epi8(needle);
    const auto half = [&] [[gnu::always_inline]] (std::size_t at) -> std::uint64_t {
        const auto* block = reinterpret_cast<const __m256i*>(p + at);
        const __m256i eq = _mm256_cmpeq_epi8(_mm256_loadu_si256(block), n);
        return static_cast<std::uint32_t>(_mm256_movemask_epi8(eq));
    };
    return half(0) | half(32) << 32;
#else
    return eq_mask_64_scalar(p, needle);
#endif
}

// Quote positions in the first 128 bytes of a frame, in order, then 128 forever.
class QuoteIter {
public:
    HFT_INLINE explicit QuoteIter(Frame frame)
        : w_(static_cast<unsigned __int128>(eq_mask_64(frame.ptr() + 64, '"')) << 64 |
             eq_mask_64(frame.ptr(), '"')) {}

    HFT_INLINE std::size_t next() {
        // Not std::countr_zero: libstdc++ rejects 128-bit integers in strict -std=c++26 mode.
        const std::size_t at = __builtin_ctzg(w_, 128);
        w_ &= w_ - 1;
        return at;
    }

    template <std::size_t N>
    HFT_INLINE void skip() {
        [this]<std::size_t... I> [[gnu::always_inline]] (std::index_sequence<I...>) {
            ((static_cast<void>(I), w_ &= w_ - 1), ...);
        }(std::make_index_sequence<N>{});
    }

private:
    unsigned __int128 w_;
};

inline constexpr std::uint64_t kAsciiZeros = 0x3030'3030'3030'3030;

HFT_INLINE std::uint64_t load8(const char* p) {
    std::uint64_t word;
    std::memcpy(&word, p, sizeof word);
    return word;
}

// Zero when all eight bytes are ASCII digits.
HFT_INLINE constexpr std::uint64_t non_digits(std::uint64_t w) {
    return ((w - kAsciiZeros) | (w + 0x4646'4646'4646'4646)) & 0x8080'8080'8080'8080;
}

// Eight ASCII digits, first digit in the lowest byte, folded by three multiply-shift steps.
HFT_INLINE constexpr std::uint64_t swar8(std::uint64_t w) {
    w = (w & 0x0F0F'0F0F'0F0F'0F0F) * 2'561 >> 8;
    w = (w & 0x00FF'00FF'00FF'00FF) * 6'553'601 >> 16;
    return (w & 0x0000'FFFF'0000'FFFF) * 42'949'672'960'001 >> 32;
}

// The first `n` bytes of `w`, right-aligned behind ASCII zeros. `n` is 1..7.
HFT_INLINE constexpr std::uint64_t leading_digits(std::uint64_t w, std::size_t n) {
    return w << (64 - 8 * n) | kAsciiZeros >> (8 * n);
}

// 1 to 18 ASCII digits.
inline std::optional<std::uint64_t> parse_uint_v1(std::string_view s) {
    if (s.empty() || s.size() > 18) return std::nullopt;
    std::uint64_t value = 0;
    for (const char b : s) {
        if (b < '0' || b > '9') return std::nullopt;
        value = value * 10 + static_cast<std::uint64_t>(b - '0');
    }
    return value;
}

// Decimal with 1 to 9 integer digits and, after a dot, 1 to 9 fractional digits.
inline std::optional<std::int64_t> parse_fixed9_v1(std::string_view s) {
    std::size_t dot = 0;
    while (dot < s.size() && s[dot] != '.') ++dot;
    const std::string_view frac = dot < s.size() ? s.substr(dot + 1) : "0";
    if (dot > 9 || frac.size() > 9) return std::nullopt;
    const auto whole = parse_uint_v1(s.substr(0, dot));
    const auto part = parse_uint_v1(frac);
    if (!whole || !part) return std::nullopt;
    return static_cast<std::int64_t>(*whole) * kFixed9Scale +
           static_cast<std::int64_t>(*part) * kPow10[9 - frac.size()];
}

HFT_COLD std::optional<std::uint64_t> scalar_uint(std::string_view s) { return parse_uint_v1(s); }

HFT_COLD std::optional<std::int64_t> scalar_fixed9(std::string_view s) {
    return parse_fixed9_v1(s);
}

// SWAR for 8 to 15 digits, scalar otherwise.
HFT_INLINE std::optional<std::uint64_t> parse_uint_v2(std::string_view s) {
    const std::size_t n = s.size() - 8;
    if (n > 7) return scalar_uint(s);
    const std::uint64_t hi = n == 0 ? kAsciiZeros : leading_digits(load8(s.data()), n);
    const std::uint64_t lo = load8(s.data() + n);
    if ((non_digits(hi) | non_digits(lo)) != 0) return std::nullopt;
    return swar8(hi) * 100'000'000 + swar8(lo);
}

// SWAR for 8 fractional and 1 to 7 integer digits, scalar for every other shape.
HFT_INLINE std::optional<std::int64_t> parse_fixed9_v2(std::string_view s) {
    const std::size_t n = s.size() - 9;
    if (n - 1 < 7 && s[n] == '.') [[likely]] {
        const std::uint64_t whole = leading_digits(load8(s.data()), n);
        const std::uint64_t frac = load8(s.data() + n + 1);
        if ((non_digits(whole) | non_digits(frac)) == 0) [[likely]] {
            return static_cast<std::int64_t>(swar8(whole)) * kFixed9Scale +
                   static_cast<std::int64_t>(swar8(frac)) * 10;
        }
    }
    return scalar_fixed9(s);
}

inline std::optional<std::uint16_t> parse_symbol(std::string_view s) {
    if (s.size() != 5 || s[0] != 'S' || s[1] != 'Y' || s[2] != 'M') return std::nullopt;
    const auto id = parse_uint_v1(s.substr(3));
    if (!id || *id >= kNumSymbols) return std::nullopt;
    return static_cast<std::uint16_t>(*id);
}

// A distinct bit for each of the seven keys.
constexpr std::uint64_t key_bit(char key) { return std::uint64_t{1} << (key & 63); }

inline constexpr std::uint64_t kAllKeys = [] {
    std::uint64_t all = 0;
    for (const char key : std::string_view("usbBaAT")) all |= key_bit(key);
    return all;
}();

template <class T, class U>
HFT_INLINE bool store(T& field, const std::optional<U>& value) {
    if (value) field = *value;
    return value.has_value();
}

// Scalar key-value scan. Accepts the seven keys in any order, each exactly once.
inline std::optional<TickerMsg> parse_ticker_v1(Frame frame) {
    const std::string_view f = frame.text();
    const std::size_t len = f.size();
    if (len == 0 || f[0] != '{') return std::nullopt;
    TickerMsg m;
    std::uint64_t seen = 0;
    std::size_t at = 1;
    while (true) {
        if (len - at < 5 || f[at] != '"' || f[at + 2] != '"' || f[at + 3] != ':') {
            return std::nullopt;
        }
        const char key = f[at + 1];
        const bool quoted = f[at + 4] == '"';
        const std::size_t start = at + 4 + quoted;
        std::size_t end = start;
        while (end < len && (quoted ? f[end] != '"' : f[end] != ',' && f[end] != '}')) ++end;
        const std::size_t after = end + quoted;
        if (after >= len) return std::nullopt;

        const std::string_view text = f.substr(start, end - start);
        bool ok = false;
        switch (key) {
            case 'u': ok = !quoted && store(m.update_id, parse_uint_v1(text)); break;
            case 's': ok = quoted && store(m.symbol_id, parse_symbol(text)); break;
            case 'b': ok = quoted && store(m.bid_px, parse_fixed9_v1(text)); break;
            case 'B': ok = quoted && store(m.bid_qty, parse_fixed9_v1(text)); break;
            case 'a': ok = quoted && store(m.ask_px, parse_fixed9_v1(text)); break;
            case 'A': ok = quoted && store(m.ask_qty, parse_fixed9_v1(text)); break;
            case 'T': ok = !quoted && store(m.ts_ms, parse_uint_v1(text)); break;
        }
        if (!ok || (seen & key_bit(key)) != 0) return std::nullopt;
        seen |= key_bit(key);
        if (f[after] == '}') {
            if (after + 1 != len || seen != kAllKeys) return std::nullopt;
            return m;
        }
        if (f[after] != ',') return std::nullopt;
        at = after + 1;
    }
}

// `text` as a little-endian word, zero-extended.
consteval std::uint64_t word(std::string_view text) {
    std::uint64_t w = 0;
    for (std::size_t i = 0; i < text.size(); ++i) {
        w |= std::uint64_t{static_cast<unsigned char>(text[i])} << (8 * i);
    }
    return w;
}

struct Separator {
    std::uint64_t text;
    std::size_t len;
};

// Text that must follow each quoted number.
inline constexpr std::array<Separator, 4> kSeparators{{
    {word(R"(","B":")"), 7},
    {word(R"(","a":")"), 7},
    {word(R"(","A":")"), 7},
    {word(R"(","T":)"), 6},
}};

// The expected key order only. An empty result means "ask the scalar parser", not "invalid".
HFT_INLINE std::optional<TickerMsg> parse_ticker_fast(Frame frame) {
    const char* p = frame.ptr();
    QuoteIter quotes(frame);

    // {"u":<digits>,"s":"SYMdd","b":" where the third quote opens the "s" key.
    // Offsets never exceed 128 + 16, so every load ends inside kParseWindow.
    std::uint64_t diff = (load8(p) ^ word(R"({"u":)")) << 24;
    quotes.skip<2>();
    const std::size_t comma = quotes.next() - 1;
    diff |= load8(p + comma) ^ word(R"(,"s":"SY)");
    const std::uint64_t tail = load8(p + comma + 8);
    diff |= (tail ^ word(R"(M00","b")")) & ~std::uint64_t{0x00FF'FF00};
    diff |= (load8(p + comma + 16) ^ word(R"(:")")) << 48;
    const std::uint64_t tens = (tail >> 8 & 0xFF) - '0';
    const std::uint64_t ones = (tail >> 16 & 0xFF) - '0';
    const std::uint64_t symbol_id = tens * 10 + ones;
    diff |= std::uint64_t{tens > 1} | std::uint64_t{ones > 9} |
            std::uint64_t{symbol_id >= kNumSymbols};

    // Four quoted numbers; each closing quote starts a known separator.
    quotes.skip<6>();
    std::size_t open = comma + 18;
    std::array<std::string_view, 4> number;
    std::size_t last_quote = 0;
    const auto field = [&]<std::size_t I> [[gnu::always_inline]] () {
        constexpr Separator sep = kSeparators[I];
        last_quote = quotes.next();
        quotes.skip<3>();
        diff |= (load8(p + last_quote) ^ sep.text) << (64 - 8 * sep.len);
        number[I] = {p + open, last_quote - open};
        open = last_quote + sep.len;
    };
    [&]<std::size_t... I> [[gnu::always_inline]] (std::index_sequence<I...>) {
        (field.template operator()<I>(), ...);
    }(std::make_index_sequence<4>{});

    // <digits>} up to the end of the frame. A last quote at 128 means "not found".
    const std::size_t ts_len = frame.size() - (open + 1);
    diff |= std::uint64_t{last_quote >= 128} | std::uint64_t{ts_len > 18};
    diff |= static_cast<unsigned char>(p[static_cast<std::ptrdiff_t>(frame.size()) - 1] ^ '}');
    if (diff != 0) [[unlikely]] return std::nullopt;

    // The last quote is real, so all quotes before it are. Every separator matched, so the
    // numbers are ordered, do not overlap and end below 128.
    const auto update_id = parse_uint_v2({p + 5, comma - 5});
    const auto ts_ms = parse_uint_v2({p + open, ts_len});
    const auto bid_px = parse_fixed9_v2(number[0]);
    const auto bid_qty = parse_fixed9_v2(number[1]);
    const auto ask_px = parse_fixed9_v2(number[2]);
    const auto ask_qty = parse_fixed9_v2(number[3]);
    if (!update_id || !ts_ms || !bid_px || !bid_qty || !ask_px || !ask_qty) [[unlikely]] {
        return std::nullopt;
    }
    return TickerMsg{*update_id, *ts_ms,   *bid_px, *bid_qty,
                     *ask_px,    *ask_qty, static_cast<std::uint16_t>(symbol_id)};
}

HFT_COLD std::optional<TickerMsg> scalar_ticker(Frame frame) { return parse_ticker_v1(frame); }

// SIMD quote mask, one schema branch and SWAR numbers. Same results as parse_ticker_v1.
HFT_INLINE std::optional<TickerMsg> parse_ticker_v2(Frame frame) {
    if (const auto m = parse_ticker_fast(frame)) [[likely]] return m;
    return scalar_ticker(frame);
}

}  // namespace hft
