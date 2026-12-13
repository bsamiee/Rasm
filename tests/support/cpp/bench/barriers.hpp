#pragma once

#include <benchmark/utils.h>

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <type_traits>
#include <vector>

namespace rasm::bench {

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Value>
concept Register_unpredictable = std::is_trivially_copyable_v<Value> && sizeof(Value) <= sizeof(void*) && (std::is_arithmetic_v<Value> || std::is_pointer_v<Value> || std::is_enum_v<Value>);

// --- [CONSTANTS] -----------------------------------------------------------------------

#if defined(__APPLE__) && defined(__aarch64__)
inline constexpr std::size_t cache_line_bytes = 128U;
#else
inline constexpr std::size_t cache_line_bytes = 64U;
#endif

// --- [SERVICES] ------------------------------------------------------------------------

class Cache_evictor final {
public:
    explicit Cache_evictor(std::size_t bytes = eviction_bytes());

    auto evict() noexcept -> void {
        std::ranges::for_each(lines_, [](Line& line) static noexcept { ++line.word; });
        benchmark::ClobberMemory();
    }

    static auto eviction_bytes() -> std::size_t;

private:
    struct alignas(cache_line_bytes) Line {
        std::uint64_t word;
    };

    std::vector<Line> lines_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Value>
    requires(!std::is_const_v<Value>)
auto make_unpredictable(Value& value) noexcept -> void {
    if constexpr (Register_unpredictable<Value>) {
        __asm__ __volatile__("" : "+r,m"(value));
    } else {
        __asm__ __volatile__("" : "+m"(value));
    }
}

}
