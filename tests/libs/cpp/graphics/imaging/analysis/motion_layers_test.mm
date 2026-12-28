#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cstdint>
#include <ranges>

#include "metal/operation.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/analysis/motion_layers.h"
#include "graphics/shading/motion.h"
}

namespace {

using test::metal::Operation_stage;
using test::metal::Picture_size;

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr std::uint32_t side = 64U;
constexpr float frame = 1.0F / 60.0F;

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("The motions of a clip, a fluid in one corner and a stroke join in pixels of the frame, and a stroke goes on over a cut", "[gpu][analysis]") {
    const bool cut = GENERATE(false, true);
    CAPTURE(cut);
    @autoreleasepool {
        const Operation_stage stage{side, side};
        const std::array layers{
            imaging_motion_layer{.field = motion_field_displacement(-1.0F / 24.0F), .corner = {0.0F, 0.0F}, .extent = {1.0F, 1.0F}, .share = 1.0F, .join = imaging_motion_join_over},
            imaging_motion_layer{.field = motion_field_velocity(0.5F), .corner = {0.0F, 0.0F}, .extent = {0.5F, 0.5F}, .share = 1.0F, .join = imaging_motion_join_added},
            imaging_motion_layer{.field = motion_field_displacement(frame), .corner = {0.0F, 0.0F}, .extent = {1.0F, 1.0F}, .share = -1.0F, .join = imaging_motion_join_over}
        };
        const auto flat = [&](std::uint32_t size, std::array<float, 4> stored) {
            return stage.plane(Picture_size{.width = size, .height = size}, [=](std::uint32_t, std::uint32_t) { return stored; });
        };
        const auto joined = stage.picture(imaging_motion_layers_plan,
            imaging_motion_stack{.layers = layers.data(), .count = std::uint32_t{layers.size()}, .seconds = -frame},
            imaging_motion_role_joined,
            {{.role = imaging_motion_role_layer, .object = flat(side / 2U, {5.0F, 0.0F, cut ? -1.0F : 1.0F, 0.0F})},
                {.role = imaging_motion_role_layer + 1U, .object = flat(8U, {15.0F, 30.0F, 0.0F, 0.0F})},
                {.role = imaging_motion_role_layer + 2U,
                    .object = stage.plane([](std::uint32_t x, std::uint32_t) static { return std::array{7.0F, -3.0F, x >= side * 3U / 4U ? 1.0F : 0.0F, 0.0F}; })}});
        std::ranges::for_each(std::views::indices(side * side) | std::views::filter([](std::uint32_t at) static { return at % side % 16U == 8U && at / side % 32U == 8U; }), [&](std::uint32_t at) {
            CAPTURE(at % side, at / side);
            const bool stroke = at % side == 56U;
            const bool fluid = at % side < 32U && at / side < 32U;
            const auto panned = cut ? 0.0F : 4.0F;
            const auto expected = stroke ? std::array{7.0F, -3.0F, 1.0F, 0.0F} : fluid ? std::array{panned - 2.0F, 4.0F, 1.0F, 0.0F} : std::array{panned, 0.0F, cut ? -1.0F : 1.0F, 0.0F};
            CHECK_THAT(joined[at], Catch::Matchers::RangeEquals(expected, test::Tolerance{1e-4}));
        });
    }
}
