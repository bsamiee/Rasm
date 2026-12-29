#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <numbers>
#include <ranges>
#include <vector>

#include "graphics/imaging/analysis/stripes.h"
#include "graphics/imaging/analysis/structure_tensor.h"
#include "metal/operation.hxx"
#include "testing/tolerance.hxx"

namespace graphics::imaging {

namespace {

using test::metal::Operation_stage;

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr std::uint32_t side = 96U;
constexpr auto rate = 0.25F;

constexpr imaging_stripes four_pixels_apart{
    .spacing = 1.0F / rate,
    .pitch = 1.0F,
    .middle = 1.0F,
    .reach = 4.0F,
    .tone = {1.0F, 0.0F, 0.0F, 0.0F},
    .course = {
        .following = 1.0F,
        .slack = 0.5F,
        .interval = 1.0F,
        .motion = {.across = {1.0F, 0.0F}, .down = {0.0F, 1.0F}, .span = -1.0F, .moment = 0.0F, .confident = 0U, .fit = shading_picture_fit_stretched}
    }
};

constexpr auto guide(imaging_guide held) -> std::uint32_t { return std::uint32_t{imaging_stripes_role_guides} + held; }

auto running(float angle) -> std::array<float, 4> {
    const auto turn = std::array{std::cos(angle), std::sin(angle)};
    return {turn[1] * turn[1], -turn[0] * turn[1], turn[0] * turn[0], 1.0F};
}

auto at(const std::vector<std::array<float, 4>>& texels, std::uint32_t x, std::uint32_t y) -> const std::array<float, 4>& { return texels[y * side + x]; }

auto apart(float from, float to) -> float { return std::abs(to - from - std::rint(to - from)); }

auto misses(auto holds) -> std::ptrdiff_t {
    return std::ranges::count_if(std::views::indices(side * side), [&](std::uint32_t place) { return !holds(place % side, place / side); });
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Rows of any width run straight up to an outline from both sides, are parted by it and need no correction of their ink", "[gpu][analysis]") {
    constexpr auto edge = side / 2U + 1U;
    const auto darkness = GENERATE(1.0F, 0.25F);
    CAPTURE(darkness);
    auto record = four_pixels_apart;
    record.crowding = {1.0F, 0.0F};
    @autoreleasepool {
        const Operation_stage stage{side, side};
        const auto form = stage.plane([](std::uint32_t x, std::uint32_t) static { return running(x < edge ? std::numbers::pi_v<float> / 2.0F : 0.0F); });
        const auto outlines = stage.plane([](std::uint32_t x, std::uint32_t) static { return std::array{x + 1U == edge ? 1.0F : 0.0F, x == edge ? 1.0F : 0.0F, 0.0F, 0.0F}; });
        const auto tone = stage.plane([darkness](std::uint32_t, std::uint32_t) { return std::array{darkness, 0.0F, 0.0F, 1.0F}; });
        const auto rows = stage.picture(imaging_stripes_plan,
            record,
            imaging_stripes_role_stripes,
            {{.role = guide(imaging_guide_form), .object = form}, {.role = guide(imaging_guide_outlines), .object = outlines}, {.role = imaging_stripes_role_tone, .object = tone}});
        CHECK(misses([&](std::uint32_t x, std::uint32_t y) {
            const auto right = x + 1U == side || x + 1U == edge || std::abs(apart(at(rows, x, y)[0], at(rows, x + 1U, y)[0]) - (x < edge ? darkness * rate : 0.0F)) < 0.01F;
            const auto down = y + 1U == side || std::abs(apart(at(rows, x, y)[0], at(rows, x, y + 1U)[0]) - (x < edge ? 0.0F : darkness * rate)) < 0.01F;
            return right && down;
        }) == 0);
        CHECK(misses([&](std::uint32_t x, std::uint32_t y) { return y + 1U == side || test::Tolerance{}(at(rows, x, y)[2], x + 1U == edge ? 2.0F : 0.0F); }) == 0);
        CHECK(misses([&](std::uint32_t x, std::uint32_t y) { return std::abs(at(rows, x, y)[3]) < 0.01F; }) == 0);
    }
}

}
