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

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Value>
concept Register_unpredictable =
    !std::is_const_v<Value> && std::is_trivially_copyable_v<Value> && sizeof(Value) <= sizeof(void*) && (std::is_arithmetic_v<Value> || std::is_pointer_v<Value> || std::is_enum_v<Value>);

// --- [CONSTANTS] -----------------------------------------------------------------------

#if defined(__APPLE__) && defined(__aarch64__)
inline constexpr std::size_t cache_line_bytes = 128U;
inline constexpr std::size_t default_llc_eviction_bytes = std::size_t{128U} * 1024U * 1024U;
#else
inline constexpr std::size_t cache_line_bytes = 64U;
inline constexpr std::size_t default_llc_eviction_bytes = std::size_t{64U} * 1024U * 1024U;
#endif

// --- [MODELS] --------------------------------------------------------------------------

struct Cache_geometry {
    std::size_t line_bytes{cache_line_bytes};
    std::size_t llc_bytes{default_llc_eviction_bytes / 2U};
    std::size_t eviction_bytes{default_llc_eviction_bytes};

    constexpr auto operator==(const Cache_geometry&) const noexcept -> bool = default;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto detected_cache_geometry() noexcept -> Cache_geometry;

// --- [SERVICES] ------------------------------------------------------------------------

class Cache_evictor final {
public:
    explicit Cache_evictor(Cache_geometry geometry = detected_cache_geometry())
        : line_bytes_{normalized_line_bytes(geometry.line_bytes)}, scratch_(word_count_for(geometry.eviction_bytes), 0U) {}

    explicit Cache_evictor(std::size_t bytes)
        : line_bytes_{normalized_line_bytes(detected_cache_geometry().line_bytes)}, scratch_(word_count_for(bytes), 0U) {}

    static auto evict(std::span<std::uint64_t> scratch, std::size_t line_bytes = detected_cache_geometry().line_bytes) noexcept -> void {
        if (scratch.empty()) {
            return;
        }
        const std::size_t words_per_line = std::ranges::max(std::size_t{1U}, normalized_line_bytes(line_bytes) / sizeof(std::uint64_t));
        const std::size_t line_count = ((scratch.size() - 1U) / words_per_line) + 1U;
        std::uint64_t digest = std::ranges::fold_left(std::views::iota(std::size_t{0U}, line_count), std::uint64_t{0U}, [scratch, words_per_line](std::uint64_t acc, std::size_t line) noexcept {
            std::uint64_t& slot = scratch[line * words_per_line];
            const std::uint64_t next = (acc >> 1U) ^ slot ^ 0x9E37'79B9'7F4A'7C15ULL;
            slot = next;
            return next;
        });
        benchmark::DoNotOptimize(digest);
        benchmark::ClobberMemory();
    }

    auto evict() noexcept -> void { evict(std::span<std::uint64_t>{scratch_}, line_bytes_); }

    auto bytes() const noexcept -> std::size_t { return scratch_.size() * sizeof(std::uint64_t); }

    auto line_bytes() const noexcept -> std::size_t { return line_bytes_; }

private:
    static constexpr auto normalized_line_bytes(std::size_t line_bytes) noexcept -> std::size_t { return line_bytes >= sizeof(std::uint64_t) ? line_bytes : cache_line_bytes; }

    static constexpr auto word_count_for(std::size_t bytes) noexcept -> std::size_t { return bytes == 0U ? std::size_t{1U} : ((bytes - 1U) / sizeof(std::uint64_t)) + 1U; }

    std::size_t line_bytes_;
    std::vector<std::uint64_t> scratch_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

#if (defined(__clang__) || defined(__GNUC__)) && !defined(__pnacl__) && !defined(__EMSCRIPTEN__)
template <Register_unpredictable Value>
auto make_unpredictable(Value& value) noexcept -> void {
    __asm__ __volatile__("" : "+r,m"(value));
}

template <typename Value>
    requires(!std::is_const_v<Value> && !Register_unpredictable<Value>)
auto make_unpredictable(Value& value) noexcept -> void {
    __asm__ __volatile__("" : "+m"(value));
}
#else
template <typename Value>
    requires(!std::is_const_v<Value>)
auto make_unpredictable(Value& value) noexcept -> void {
    benchmark::DoNotOptimize(value);
}
#endif

template <typename Value>
    requires(!std::is_const_v<Value> && std::is_nothrow_move_constructible_v<Value>)
auto unpredictable(Value value [[clang::lifetimebound]]) noexcept -> Value {
    make_unpredictable(value);
    return value;
}

inline auto evict_llc(std::span<std::uint64_t> scratch) noexcept -> void { Cache_evictor::evict(scratch); }

inline auto evict_llc(std::size_t bytes) -> void { Cache_evictor{bytes}.evict(); }

inline auto evict_llc() -> void { Cache_evictor{}.evict(); }

}
