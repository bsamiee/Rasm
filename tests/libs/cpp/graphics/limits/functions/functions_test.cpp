#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_range.hpp>

#include <algorithm>
#include <bit>
#include <cmath>
#include <cstdint>
#include <functional>
#include <limits>
#include <random>
#include <ranges>
#include <span>

#include "functions.hpp"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

constexpr float infinity = std::numeric_limits<float>::infinity();
constexpr float nothing = std::numeric_limits<float>::quiet_NaN();
constexpr auto last_count = std::numeric_limits<std::uint32_t>::max();
constexpr std::size_t roughness = 16;
constexpr std::size_t ior = 17;
constexpr std::size_t specular_weight = 15;

auto surface(const std::uint32_t seed) -> functions::Surface {
    std::minstd_rand draws{seed};
    const auto drawn = [&](const float least, const float most) { return std::uniform_real_distribution<float>{least, most}(draws); };
    auto held = functions::dielectric();
    std::ranges::for_each(std::views::iota(0UZ, 4UZ), [&](const std::size_t lane) { held.lanes[lane] = drawn(0.05F, 1.0F); });
    held.lanes[roughness] = drawn(0.05F, 1.0F);
    held.lanes[ior] = drawn(1.2F, 2.5F);
    return held;
}

auto farthest(const functions::Surface& left, const functions::Surface& right) -> float {
    return std::ranges::max(std::views::zip_transform([](const float a, const float b) { return std::isfinite(a) && std::isfinite(b) ? std::abs(a - b) / std::max(1.0F, std::abs(b)) : infinity; }, left.lanes, right.lanes));
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("a fold runs the rounds its count asks for and never more than its limit", "[limits]") {
    const auto [wanted, want] = GENERATE(table<std::uint32_t, std::uint32_t>({
        {0U, 0U}, {1U, 1U}, {11U, 11U}, {12U, 12U}, {13U, 12U}, {std::bit_cast<std::uint32_t>(0.6F), 12U}, {std::bit_cast<std::uint32_t>(-1), 12U}, {last_count, 12U}
    }));
    CAPTURE(wanted);
    CHECK(functions::rounds(wanted) == want);
}

TEST_CASE("a fold over a computed count runs its whole rounds, and none for a count below one", "[limits]") {
    const auto [wanted, want] = GENERATE(table<float, std::uint32_t>({
        {0.0F, 0U}, {-0.0F, 0U}, {0.999F, 0U}, {1.0F, 1U}, {11.5F, 11U}, {12.0F, 12U}, {12.5F, 12U}, {4294967296.0F, 12U}, {infinity, 12U}, {-1.0F, 0U}, {-infinity, 0U}, {nothing, 0U}
    }));
    CAPTURE(wanted);
    CHECK(functions::rounds(wanted) == want);
}

TEST_CASE("octaves of any detail stay at the limit a host is told", "[limits]") {
    const auto detail = GENERATE(16.0F, 24.0F, 1e7F, 4294967296.0F, std::numeric_limits<float>::max(), infinity, nothing, -1.0F, -infinity);
    const auto gain = GENERATE(0.5F, 1.0F, 2.0F, infinity, nothing);
    CAPTURE(detail, gain);
    CHECK(functions::octaves({.detail = detail, .roughness = gain, .lacunarity = 2.0F}) <= functions::octave_limit());
}

TEST_CASE("a detail within the limit runs one octave more than its whole part", "[limits]") {
    const auto [detail, want] = GENERATE(table<float, std::uint32_t>({{0.0F, 1U}, {0.25F, 2U}, {1.0F, 2U}, {5.5F, 7U}, {15.0F, 16U}}));
    CAPTURE(detail);
    CHECK(functions::octaves({.detail = detail, .roughness = 0.5F, .lacunarity = 2.0F}) == want);
}

TEST_CASE("mixing a surface with itself at any share gives that surface back", "[limits]") {
    const auto share = GENERATE(0.0F, 0.3F, 0.5F, 1.0F);
    const auto one = surface(GENERATE(range(1U, 9U)));
    CAPTURE(share);
    CHECK(farthest(functions::mixed(one, one, share), one) < 1e-3F);
}

TEST_CASE("a share of none or all gives one side back, whatever the other holds", "[limits]") {
    const auto seed = GENERATE(range(1U, 9U));
    const auto one = surface(seed);
    const auto other = surface(seed + 100U);
    CHECK(farthest(functions::mixed(one, other, 0.0F), one) < 1e-3F);
    CHECK(farthest(functions::mixed(one, other, 1.0F), other) < 1e-3F);
}

TEST_CASE("a mixture is never smoother than the smoother of its sides", "[limits]") {
    const auto dark = GENERATE(0, 1, 2, 3);
    const auto share = GENERATE(0.001F, 0.5F, 0.999F);
    const auto seed = GENERATE(range(1U, 9U));
    auto one = surface(seed);
    auto other = surface(seed + 100U);
    one.lanes[specular_weight] = (dark & 1) != 0 ? 0.0F : 1.0F;
    other.lanes[specular_weight] = (dark & 2) != 0 ? 0.0F : 1.0F;
    CAPTURE(dark, share, one.lanes[roughness], other.lanes[roughness]);
    CHECK(functions::mixed(one, other, share).lanes[roughness] >= std::min(one.lanes[roughness], other.lanes[roughness]) - 1e-3F);
}
