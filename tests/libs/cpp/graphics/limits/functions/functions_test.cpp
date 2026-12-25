#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <cstdint>
#include <limits>

#include "catch2/deadline.hpp"
#include "functions.hpp"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

constexpr float infinity = std::numeric_limits<float>::infinity();
constexpr float nothing = std::numeric_limits<float>::quiet_NaN();
constexpr auto last_count = std::numeric_limits<std::uint32_t>::max();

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
