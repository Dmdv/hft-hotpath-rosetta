// Fixed-capacity containers: no heap, and no memset when they are created.
#pragma once

#include <bit>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <optional>
#include <span>
#include <utility>

#define HFT_INLINE [[gnu::always_inline]] inline
#define HFT_COLD [[gnu::cold, gnu::noinline]] inline

namespace hft {

// Vector with inline storage, the shape of std::inplace_vector (P0843).
template <class T, std::size_t N>
class InplaceVector {
public:
    // Writes the length only; the N slots stay uninitialized.
    HFT_INLINE InplaceVector() noexcept {}
    InplaceVector(const InplaceVector&) = delete("a copy would hide an O(N) cost");
    InplaceVector& operator=(const InplaceVector&) = delete("a copy would hide an O(N) cost");
    HFT_INLINE ~InplaceVector() {
        if constexpr (!std::is_trivially_destructible_v<T>) clear();
    }

    HFT_INLINE std::size_t size() const noexcept { return len_; }

    // Returns false when the vector is full.
    HFT_INLINE bool push(T value) {
        if (len_ == N) return false;
        push_unchecked(std::move(value));
        return true;
    }

    // Precondition: size() < N.
    HFT_INLINE void push_unchecked(T value) {
        std::construct_at(slots_.data + len_, std::move(value));
        ++len_;
    }

    std::optional<T> pop() {
        if (len_ == 0) return std::nullopt;
        T* last = slots_.data + --len_;
        std::optional<T> value(std::move(*last));
        std::destroy_at(last);
        return value;
    }

    void clear() {
        while (pop()) {}
    }

    HFT_INLINE std::span<const T> view() const noexcept { return {slots_.data, len_}; }

private:
    union Slots {
        T data[N];
        Slots() noexcept {}
        ~Slots() {}
    };

    std::size_t len_ = 0;
    Slots slots_;
};

// Pool of up to 64 objects with stable slots, the idea behind std::hive (P0447).
// Insert and erase are O(1) and never move another element.
template <class T, std::size_t Cap>
    requires(Cap >= 1 && Cap <= 64)
class FixedHive {
public:
    FixedHive() noexcept {}
    FixedHive(const FixedHive&) = delete("handles belong to one pool");
    FixedHive& operator=(const FixedHive&) = delete("handles belong to one pool");
    ~FixedHive() {
        for (std::size_t slot = 0; slot < Cap; ++slot) erase(slot);
    }

    std::size_t size() const noexcept { return Cap - std::popcount(free_); }

    // Takes the lowest free slot and returns its handle.
    std::optional<std::size_t> insert(T value) {
        if (free_ == 0) return std::nullopt;
        const std::size_t slot = std::countr_zero(free_);
        free_ &= free_ - 1;
        std::construct_at(slots_.data + slot, std::move(value));
        return slot;
    }

    const T* get(std::size_t slot) const noexcept {
        return is_live(slot) ? slots_.data + slot : nullptr;
    }

    std::optional<T> erase(std::size_t slot) {
        if (!is_live(slot)) return std::nullopt;
        free_ |= std::uint64_t{1} << slot;
        std::optional<T> value(std::move(slots_.data[slot]));
        std::destroy_at(slots_.data + slot);
        return value;
    }

private:
    union Slots {
        T data[Cap];
        Slots() noexcept {}
        ~Slots() {}
    };

    bool is_live(std::size_t slot) const noexcept { return slot < Cap && !(free_ >> slot & 1); }

    std::uint64_t free_ = ~std::uint64_t{0} >> (64 - Cap);
    Slots slots_;
};

}  // namespace hft
