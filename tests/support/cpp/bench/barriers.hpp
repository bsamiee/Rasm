#pragma once

#include <benchmark/utils.h>

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <ranges>
#include <span>
#include <type_traits>
#include <vector>

namespace rasm::bench {

// --- [CONSTANTS] -----------------------------------------------------------------------

inline constexpr std::size_t cache_line_bytes = 64U;
inline constexpr std::size_t default_llc_eviction_bytes = std::size_t{64U} * 1024U * 1024U;

// --- [SERVICES] ------------------------------------------------------------------------

class Cache_evictor final {
public:
    explicit Cache_evictor(std::size_t bytes = default_llc_eviction_bytes)
        : scratch_(std::ranges::max(std::size_t{1U}, bytes / sizeof(std::uint64_t)), 0U) {}

    static auto evict(std::span<std::uint64_t> scratch) noexcept -> void {
        if (scratch.empty()) {
            return;
        }
        constexpr auto words_per_line = static_cast<std::ptrdiff_t>(cache_line_bytes / sizeof(std::uint64_t));
        std::uint64_t digest = std::ranges::fold_left(
            scratch | std::views::stride(words_per_line),
            std::uint64_t{0U},
            [](std::uint64_t acc, std::uint64_t& slot) static noexcept {
                const std::uint64_t next = (slot ^ acc) + 1U;
                slot = next;
                return next;
            });
        benchmark::DoNotOptimize(digest);
        benchmark::ClobberMemory();
    }

    auto evict() noexcept -> void { evict(std::span<std::uint64_t>{scratch_}); }

    auto bytes() const noexcept -> std::size_t { return scratch_.size() * sizeof(std::uint64_t); }

private:
    std::vector<std::uint64_t> scratch_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Value>
auto make_unpredictable(Value& value) noexcept -> void {
#if defined(__clang__) || defined(__GNUC__)
    if constexpr (std::is_trivially_copyable_v<Value> && sizeof(Value) <= sizeof(void*) && (std::is_integral_v<Value> || std::is_pointer_v<Value> || std::is_enum_v<Value>)) {
        __asm__ __volatile__("" : "+r"(value));
    } else {
        __asm__ __volatile__("" : "+m"(value));
    }
#else
    benchmark::DoNotOptimize(value);
#endif
}

template <typename Value>
    requires std::is_nothrow_move_constructible_v<Value>
auto unpredictable(Value value) noexcept -> Value {
    make_unpredictable(value);
    return value;
}

inline auto evict_llc(std::span<std::uint64_t> scratch) noexcept -> void { Cache_evictor::evict(scratch); }

inline auto evict_llc(std::size_t bytes = default_llc_eviction_bytes) -> void {
    const std::size_t word_count = std::ranges::max(std::size_t{1U}, bytes / sizeof(std::uint64_t));
    std::vector<std::uint64_t> scratch(word_count, 0U);
    Cache_evictor::evict(std::span<std::uint64_t>{scratch});
}

}
