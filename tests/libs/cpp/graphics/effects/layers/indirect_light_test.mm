#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <limits>
#include <numbers>
#include <ranges>

#include "graphics/effects/layers/indirect_light.h"
#include "metal/operation.hpp"

namespace effects {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr std::uint32_t side = 128U;
constexpr effect_indirect_light plain_light{.shade = 1, .reach = std::numeric_limits<float>::infinity(), .tint = {1, 1, 1}, .spill = 1, .elevation = 0.6F, .spacing = 1U};

auto disc(float x, float y, float radius) {
    return [=](std::uint32_t column, std::uint32_t row) -> std::array<float, 4> {
        const auto cover = std::clamp(radius + 0.5F - std::hypot(static_cast<float>(column) + 0.5F - x, static_cast<float>(row) + 0.5F - y), 0.0F, 1.0F);
        return {cover, cover, cover, cover};
    };
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A wall one pixel thick lets no light past", "[gpu][light]") {
    @autoreleasepool {
        const test::metal::Operation_stage stage{side, side};
        const auto wall = [](std::uint32_t column, std::uint32_t) static -> std::array<float, 4> { return {column == 64U ? 1.0F : 0.0F, 0, 0, 0}; };
        const auto light = stage.picture(effect_indirect_light_plan,
            plain_light,
            effect_indirect_light_role_light,
            {{.role = effect_indirect_light_role_scene, .object = stage.plane(disc(40, 64, 6))}, {.role = effect_indirect_light_role_walls, .object = stage.plane(wall)}});
        CHECK(light[(64U * side) + 56U][0] > 0.05F);
        CHECK(std::ranges::none_of(std::views::indices(side * side), [&](std::uint32_t at) { return at % side > 64U && light[at][0] > 0.0F; }));
    }
}

TEST_CASE("A lamp of any size lights a place by the angle it covers there, and holds steady as it moves between pixels", "[gpu][light]") {
    @autoreleasepool {
        const auto radius = GENERATE(1.0F, 4.0F);
        const auto shift = GENERATE(0.0F, 0.25F, 0.5F, 0.75F);
        CAPTURE(radius, shift);
        const test::metal::Operation_stage stage{side, side};
        const auto light = stage.picture(
            effect_indirect_light_plan, plain_light, effect_indirect_light_role_light, {{.role = effect_indirect_light_role_scene, .object = stage.plane(disc(64.5F + shift, 24.5F, radius))}});
        const auto covered = std::asin(double{radius} / std::hypot(double{shift}, 40.0)) * std::numbers::inv_pi;
        CHECK_THAT(double{light[(64U * side) + 64U][0]}, Catch::Matchers::WithinRel(covered, 0.15));
    }
}

}
