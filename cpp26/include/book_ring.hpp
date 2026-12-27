// Top-8 quote ladder, integer microprice and a single-producer single-consumer ring.
#pragma once

#include <array>
#include <atomic>
#include <cstddef>
#include <cstring>
#include <memory>

#include "hft_containers.hpp"
#include "simd_parser.hpp"

namespace hft {

inline constexpr std::size_t kLevels = 8;
using Side = std::array<std::int64_t, kLevels>;

// Price of an empty slot. Its quantity is 0. kNoAsk is above every Fixed9 price.
inline constexpr std::int64_t kNoBid = 0;
inline constexpr std::int64_t kNoAsk = 0x7F7F'7F7F'7F7F'7F7F;

consteval Side filled(std::int64_t value) {
    Side side;
    side.fill(value);
    return side;
}

// Drops the first `stale` values and puts `value` in front of the rest, without a branch: the
// result is an 8-wide window over [_, old values.., empty..].
template <std::int64_t Empty>
HFT_INLINE void replace_top(Side& side, std::size_t stale, std::int64_t value, bool remove) {
    struct Parts {
        std::int64_t front;
        Side old, tail;
    };
    using Window = std::array<std::int64_t, 2 * kLevels + 1>;
    auto window = std::bit_cast<Window>(Parts{value, side, filled(Empty)});
    window[stale] = value;
    std::memcpy(side.data(), window.data() + stale + remove, sizeof side);
}

// The definition, for every input.
HFT_COLD std::int64_t microprice_i128(std::int64_t bid_px, std::int64_t bid_qty,
                                      std::int64_t ask_px, std::int64_t ask_qty) {
    const __int128 denom = static_cast<__int128>(bid_qty) + ask_qty;
    if (denom <= 0) return 0;
    const __int128 num =
        static_cast<__int128>(bid_px) * ask_qty + static_cast<__int128>(ask_px) * bid_qty;
    return static_cast<std::int64_t>(num / denom);
}

// Mid price weighted by the opposite quantity; 0 when the total quantity is not positive.
//
// The definition, (bid_px * ask_qty + ask_px * bid_qty) / (bid_qty + ask_qty), needs a 128-bit
// division, which is a library call. For an ordinary book it equals
// bid_px + spread * bid_qty / (bid_qty + ask_qty): one 64-bit division.
HFT_INLINE std::int64_t compute_microprice(std::int64_t bid_px, std::int64_t bid_qty,
                                           std::int64_t ask_px, std::int64_t ask_qty) {
    const std::uint64_t spread = std::uint64_t(ask_px) - std::uint64_t(bid_px);
    const bool none_negative =
        (bid_px | bid_qty | ask_px | ask_qty | static_cast<std::int64_t>(spread)) >= 0;
    const std::uint64_t denom = std::uint64_t(bid_qty) + std::uint64_t(ask_qty);
    const auto num = static_cast<unsigned __int128>(spread) * std::uint64_t(bid_qty);
    if (none_negative && denom != 0 && num >> 64 == 0) [[likely]] {
        return bid_px + static_cast<std::int64_t>(static_cast<std::uint64_t>(num) / denom);
    }
    return microprice_i128(bid_px, bid_qty, ask_px, ask_qty);
}

// The last eight best quotes per side that newer quotes have not crossed, best first. This is not
// market depth: a book ticker carries the top of the book only. 256 bytes, two 128-byte lines.
struct alignas(128) FlatBook {
    Side bid_px = filled(kNoBid);
    Side bid_qty = filled(0);
    Side ask_px = filled(kNoAsk);
    Side ask_qty = filled(0);

    // A book ticker states the best price of each side. Quotes at that price or better are stale
    // and go away; the new quote goes on top, unless its quantity is 0.
    HFT_INLINE void apply(const TickerMsg& m) {
        std::size_t bids = 0, asks = 0;
        for (std::size_t i = 0; i < kLevels; ++i) bids += bid_px[i] >= m.bid_px;
        for (std::size_t i = 0; i < kLevels; ++i) asks += ask_px[i] <= m.ask_px;
        const bool bid_gone = m.bid_qty == 0, ask_gone = m.ask_qty == 0;
        replace_top<kNoBid>(bid_px, bids, m.bid_px, bid_gone);
        replace_top<0>(bid_qty, bids, m.bid_qty, bid_gone);
        replace_top<kNoAsk>(ask_px, asks, m.ask_px, ask_gone);
        replace_top<0>(ask_qty, asks, m.ask_qty, ask_gone);
    }

    HFT_INLINE std::int64_t best_bid_px() const { return bid_px[0]; }
    HFT_INLINE std::int64_t best_bid_qty() const { return bid_qty[0]; }
    HFT_INLINE std::int64_t best_ask_px() const { return ask_px[0]; }
    HFT_INLINE std::int64_t best_ask_qty() const { return ask_qty[0]; }

    HFT_INLINE std::int64_t microprice() const {
        return compute_microprice(best_bid_px(), best_bid_qty(), best_ask_px(), best_ask_qty());
    }

    // Folds all 32 stored values, not only the top of the book.
    std::uint64_t fold_depth(std::uint64_t acc) const {
        for (const Side* side : {&bid_px, &bid_qty, &ask_px, &ask_qty}) {
            for (const std::int64_t v : *side) acc = fold(acc, v);
        }
        return acc;
    }
};
static_assert(sizeof(FlatBook) == 256 && alignof(FlatBook) == 128);

struct BookEvent {
    std::uint64_t update_id;
    std::int64_t bid_px;
    std::int64_t ask_px;
    std::int64_t microprice;

    bool operator==(const BookEvent&) const = default;

    HFT_INLINE std::uint64_t fold_into(std::uint64_t acc) const {
        acc = fold(acc, update_id);
        acc = fold(acc, bid_px);
        acc = fold(acc, ask_px);
        return fold(acc, microprice);
    }
};
static_assert(sizeof(BookEvent) == 32);

// Makes everything done so far visible before the new index. A release store would be enough by the
// memory model, but without the barrier the two-thread check read stale slots on GitHub's arm64
// runners (virtual machines on Neoverse N2 and V3). See docs/ARCHITECTURE.md.
HFT_INLINE void publish(std::atomic<std::size_t>& index, std::size_t value) {
    std::atomic_thread_fence(std::memory_order_release);
    index.store(value, std::memory_order_release);
}

// Lock-free ring for exactly one producer thread and one consumer thread. The indices only grow;
// `index % Cap` selects the slot.
template <std::size_t Cap>
    requires(std::has_single_bit(Cap))
struct SpscRing {
    // Written by the producer only.
    struct alignas(128) ProducerSide {
        std::atomic<std::size_t> write_idx{0};
        std::size_t cached_read = 0;
    };
    // Written by the consumer only.
    struct alignas(128) ConsumerSide {
        std::atomic<std::size_t> read_idx{0};
        std::size_t cached_write = 0;
    };

    ProducerSide producer;
    ConsumerSide consumer;
    alignas(128) BookEvent slots[Cap];

    // Producer thread only. Returns false when the ring is full.
    HFT_INLINE bool try_push(const BookEvent& event) {
        const std::size_t w = producer.write_idx.load(std::memory_order_relaxed);
        if (w - producer.cached_read == Cap) {
            producer.cached_read = consumer.read_idx.load(std::memory_order_acquire);
            if (w - producer.cached_read == Cap) return false;
        }
        slots[w % Cap] = event;
        publish(producer.write_idx, w + 1);
        return true;
    }

    // Consumer thread only. Returns false when the ring is empty.
    HFT_INLINE bool try_pop(BookEvent& event) {
        const std::size_t r = consumer.read_idx.load(std::memory_order_relaxed);
        if (r == consumer.cached_write) {
            consumer.cached_write = producer.write_idx.load(std::memory_order_acquire);
            if (r == consumer.cached_write) return false;
        }
        event = slots[r % Cap];
        publish(consumer.read_idx, r + 1);
        return true;
    }
};

using Ring = SpscRing<65'536>;
static_assert(offsetof(Ring, consumer) - offsetof(Ring, producer) >= 128);
static_assert(offsetof(Ring, slots) - offsetof(Ring, consumer) >= 128);
static_assert(alignof(Ring) == 128);

}  // namespace hft
