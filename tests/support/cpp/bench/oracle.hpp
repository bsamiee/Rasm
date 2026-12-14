#pragma once

#include <benchmark/state.h>

#include <algorithm>
#include <bit>
#include <cmath>
#include <cstdint>
#include <limits>
#include <optional>
#include <span>
#include <string>
#include <string_view>

namespace rasm::bench {

// --- [CONSTANTS] -----------------------------------------------------------------------

inline constexpr std::uint64_t digest_seed = 0xCBF2'9CE4'8422'2325ULL;

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto mix_u64(std::uint64_t state, std::uint64_t value) noexcept [[clang::nonallocating]] -> std::uint64_t {
    const auto seed = value + 0x9E37'79B9'7F4A'7C15ULL;
    const auto first = (seed ^ (seed >> 30U)) * 0xBF58'476D'1CE4'E5B9ULL;
    const auto second = (first ^ (first >> 27U)) * 0x94D0'49BB'1331'11EBULL;
    return (state ^ second ^ (second >> 31U)) * 0x0000'0100'0000'01B3ULL;
}

constexpr auto mix_f64(std::uint64_t state, double value) noexcept [[clang::nonallocating]] -> std::uint64_t {
    const double canonical = std::isnan(value) ? std::numeric_limits<double>::quiet_NaN() : value + 0.0;
    return mix_u64(state, std::bit_cast<std::uint64_t>(canonical));
}

constexpr auto mix_f32(std::uint64_t state, float value) noexcept [[clang::nonallocating]] -> std::uint64_t {
    const float canonical = std::isnan(value) ? std::numeric_limits<float>::quiet_NaN() : value + 0.0F;
    return mix_u64(state, std::uint64_t{std::bit_cast<std::uint32_t>(canonical)});
}

constexpr auto digest_floats(std::span<const float> values, std::uint64_t seed = digest_seed) noexcept [[clang::nonallocating]] -> std::uint64_t {
    return std::ranges::fold_left(values, seed, [](std::uint64_t acc, float sample) static noexcept { return mix_f32(acc, sample); });
}

constexpr auto digest_doubles(std::span<const double> values, std::uint64_t seed = digest_seed) noexcept [[clang::nonallocating]] -> std::uint64_t {
    return std::ranges::fold_left(values, seed, [](std::uint64_t acc, double sample) static noexcept { return mix_f64(acc, sample); });
}

inline auto verify_oracle(benchmark::State& state, bool holds, std::string_view message) -> void {
    const auto failure = holds || state.skipped() ? std::nullopt : std::optional{message};
    std::ranges::for_each(failure, [&state](auto reason) { state.SkipWithError(std::string{reason}); });
}

}
