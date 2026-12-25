#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_range.hpp>

#include <bit>
#include <cstddef>
#include <cstdint>
#include <limits>

#include "catch2/deadline.hpp"
#include "functions.hpp"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

constexpr float infinity = std::numeric_limits<float>::infinity();
constexpr float nothing = std::numeric_limits<float>::quiet_NaN();
constexpr auto last_count = std::numeric_limits<std::uint32_t>::max();

enum Word : std::size_t {
    scale_x,
    scale_y,
    drift_x,
    drift_y,
    evolution,
    detail,
    roughness,
    lacunarity,
    distortion,
    dimensions,
    basis,
    fractal,
    offset,
    gain,
    feature,
    exponent,
    randomness,
    smoothness,
    frequency,
    anisotropy,
    orientation,
    depth,
    wave,
    profile,
    phase,
    detail_scale
};

auto source(const std::uint32_t chosen, const std::uint32_t measured) -> functions::Noise {
    functions::Noise held{};
    const auto set = [&](const Word word, const float value) { held.words[word] = std::bit_cast<std::uint32_t>(value); };
    set(scale_x, 1.0F);
    set(scale_y, 1.0F);
    set(detail, 1.0F);
    set(roughness, 0.5F);
    set(lacunarity, 2.0F);
    set(distortion, 0.5F);
    set(offset, 1.0F);
    set(gain, 1.0F);
    set(exponent, 2.0F);
    set(randomness, 1.0F);
    set(smoothness, 0.25F);
    set(frequency, 1.0F);
    set(detail_scale, 1.0F);
    held.words[dimensions] = 2U;
    held.words[depth] = 2U;
    held.words[basis] = chosen;
    held.words[feature] = measured;
    return held;
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("a strided fold visits each index below its limit and ends where the next step would wrap", "[limits]") {
    const auto [range, want] = GENERATE(table<functions::Range, functions::Rounds>(
        {{{.first = 0U, .limit = 7U, .stride = 3U}, {.count = 3U, .last = 6U}},
            {{.first = 0U, .limit = 6U, .stride = 3U}, {.count = 2U, .last = 3U}},
            {{.first = 5U, .limit = 5U, .stride = 1U}, {.count = 0U, .last = 0U}},
            {{.first = 6U, .limit = 5U, .stride = 1U}, {.count = 0U, .last = 0U}},
            {{.first = 0U, .limit = 5U, .stride = 0U}, {.count = 0U, .last = 0U}},
            {{.first = last_count - 2U, .limit = last_count, .stride = 1U}, {.count = 2U, .last = last_count - 1U}},
            {{.first = 0U, .limit = last_count, .stride = last_count - 1U}, {.count = 2U, .last = last_count - 1U}}}));
    CAPTURE(range.first, range.limit, range.stride);
    const test::Deadline deadline;
    CHECK(functions::rounds(range) == want);
}

TEST_CASE("octaves of any detail stay at the limit a host is told", "[limits]") {
    const auto asked = GENERATE(24.0F, 1e7F, 4294967296.0F, std::numeric_limits<float>::max(), infinity, nothing, -1.0F, -infinity);
    const auto kept = GENERATE(0.5F, 1.0F, 2.0F, infinity, nothing);
    CAPTURE(asked, kept);
    const test::Deadline deadline;
    CHECK(functions::octaves({.detail = asked, .roughness = kept, .lacunarity = 2.0F}) <= functions::octave_limit());
}

TEST_CASE("a detail within the limit runs one octave more than its whole part", "[limits]") {
    const auto [asked, want] = GENERATE(table<float, std::uint32_t>({{0.0F, 1U}, {0.25F, 2U}, {1.0F, 2U}, {5.5F, 7U}, {15.0F, 16U}}));
    CAPTURE(asked);
    CHECK(functions::octaves({.detail = asked, .roughness = 0.5F, .lacunarity = 2.0F}) == want);
}

TEST_CASE("noise returns whatever number stands where its record holds a measure", "[limits]") {
    const auto word = GENERATE(scale_x,
        scale_y,
        drift_x,
        evolution,
        detail,
        roughness,
        lacunarity,
        distortion,
        dimensions,
        offset,
        gain,
        exponent,
        randomness,
        smoothness,
        frequency,
        anisotropy,
        orientation,
        depth,
        phase,
        detail_scale);
    const auto chosen = GENERATE(range(0U, 6U));
    const auto measured = GENERATE(range(0U, 4U));
    const auto footprint = GENERATE(0.0F, 0.3F);
    const auto bits = GENERATE(0U,
        1U,
        last_count,
        std::bit_cast<std::uint32_t>(0.6F),
        std::bit_cast<std::uint32_t>(-1.0F),
        std::bit_cast<std::uint32_t>(1e6F),
        std::bit_cast<std::uint32_t>(1e30F),
        std::bit_cast<std::uint32_t>(infinity),
        std::bit_cast<std::uint32_t>(-infinity),
        std::bit_cast<std::uint32_t>(nothing));
    auto held = source(chosen, measured);
    held.words[word] = bits;
    CAPTURE(chosen, measured, static_cast<std::size_t>(word), bits, footprint);
    const test::Deadline deadline;
    functions::noise(held, {0.3F, 1.7F, 0.2F, 0.9F}, footprint);
    SUCCEED();
}
