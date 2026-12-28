#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <initializer_list>
#include <limits>
#include <vector>

#include "metal/operation.hpp"

extern "C" {
#include "graphics/effects/ground/weather.h"
}

namespace effects {

using Catch::Matchers::WithinAbs;
using Catch::Matchers::WithinRel;

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr std::uint32_t side = 64;

auto falling(float rate, float frozen, float hours) -> shading_weather_spell {
    return {
        .wind = {.velocity = {0, 0, 0}, .roughness = 0.03F, .gustiness = 0, .gust_length = 20, .gust_life = 10, .seed = 1},
        .fall = {.rate = rate, .frozen = frozen, .temperature = 262, .mist = 0, .seed = 3},
        .seconds = 3600 * hours,
        .onset = 0,
        .drying = 0.5F,
        .air = frozen > 0 ? 268.0F : 283.0F,
        .sunshine = 0
    };
}

auto asphalt_from_above(shading_weather_storm storm, double hours) -> effect_ground_weather_scene {
    return {
        .time = 3600 * hours,
        .surroundings = {},
        .storm = storm,
        .ground =
            {.soil = {.porosity = 0.12F, .depth = 0.006F, .seepage = 0, .roughness = 0.002F, .hollows = 0.006F, .spacing = 2.5F, .run = 4, .seed = 2},
                .snow =
                    {.density = 100,
                        .repose = {0.6F, 1.0F},
                        .drifting = 0,
                        .drift = 3,
                        .raggedness = 0,
                        .melt_height = -100'000,
                        .feather = 1,
                        .color = {0.9F, 0.9F, 0.9F},
                        .relief = 0,
                        .sparkle = 0,
                        .facets = 0},
                .turbidity = 5},
        .view =
            {.camera =
                    {.view_to_world = {.rows = {{1, 0, 0, 0}, {0, 0, -1, 0}, {0, 1, 0, 0}, {0, 20, 0, 1}}},
                        .lens = {.kind = shading_camera_projection_rectilinear, .width = side, .height = side, .size = {1, 1}}},
                .depth = {.scale = 1, .offset = 0, .empty = std::numeric_limits<float>::infinity(), .reciprocal = 0},
                .jitter = {}},
        .whole = {},
        .shelter = {},
        .light = {.direction = {0, 1, 0}, .sun = {1, 1, 1}, .sky = {0.3F, 0.3F, 0.3F}},
        .level = 0,
        .steps = 16,
        .encoding = {}
    };
}

auto settled(const test::metal::Operation_stage& stage, const effect_ground_weather_scene& scene, std::initializer_list<test::metal::Supplied> supplied = {}) -> std::vector<std::array<float, 4>> {
    return stage.picture(effect_ground_weather_plan, scene, effect_ground_weather_role_settled, supplied);
}

auto facing(const test::metal::Operation_stage& stage, float slope) -> test::metal::Supplied {
    return {.role = effect_ground_weather_role_normals, .object = stage.plane([slope](std::uint32_t, std::uint32_t) { return std::array{std::sin(slope), std::cos(slope), 0.0F, 0.0F}; })};
}

auto mean_of(const std::vector<std::array<float, 4>>& pixels, std::size_t lane) -> double {
    return std::ranges::fold_left(pixels, 0.0, [lane](double sum, const std::array<float, 4>& texel) { return sum + double{texel[lane]}; }) / static_cast<double>(pixels.size());
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Ground dries from its crowns while its hollows still hold water", "[gpu][ground]") {
    @autoreleasepool {
        const test::metal::Operation_stage stage{side, side};
        const auto after = [&](double hours) { return settled(stage, asphalt_from_above({.spells = {falling(8, 0, 1), falling(0, 0, 1)}, .count = 2}, hours)); };
        CHECK_THAT(mean_of(after(1), 0U), WithinAbs(1.0, 1e-3));
        const auto dried = after(2.5);
        const auto pooled = [](const std::array<float, 4>& texel) static { return texel[2] > 0.5F; };
        const auto bare = [](const std::array<float, 4>& texel) static { return texel[0] < 0.5F; };
        CHECK(std::ranges::any_of(dried, pooled));
        CHECK(std::ranges::any_of(dried, bare));
        CHECK(std::ranges::none_of(dried, [&](const std::array<float, 4>& texel) { return pooled(texel) && bare(texel); }));
        CHECK_THAT(mean_of(after(49), 0U), WithinAbs(0.0, 1e-3));
    }
}

TEST_CASE("Water that runs down a slope is as thick as Nusselt gives", "[gpu][ground]") {
    const auto slope = GENERATE(0.5235988F, 1.2F);
    CAPTURE(slope);
    @autoreleasepool {
        const test::metal::Operation_stage stage{side, side};
        const auto scene = asphalt_from_above({.spells = {falling(20, 0, 1)}, .count = 1}, 1);
        const double flow = 20 / 3.6e6 * std::cos(double{slope}) * double{scene.ground.soil.run};
        CHECK_THAT(mean_of(settled(stage, scene, {facing(stage, slope)}), 1U), WithinRel(1000 * std::cbrt(3 * 1e-6 * flow / (9.81 * std::sin(double{slope}))), 0.02));
    }
}

TEST_CASE("Snow lies as deep as its water over its density on level ground and leaves a wall bare", "[gpu][ground]") {
    @autoreleasepool {
        const test::metal::Operation_stage stage{side, side};
        const auto scene = asphalt_from_above({.spells = {falling(2, 1, 1)}, .count = 1}, 1);
        CHECK_THAT(mean_of(settled(stage, scene), 3U), WithinRel(20.0, 0.02));
        CHECK_THAT(mean_of(settled(stage, scene, {facing(stage, 1.5707963F)}), 3U), WithinAbs(0.0, 1e-3));
    }
}

TEST_CASE("Snow thaws by 0.05 mm of water an hour for each kelvin over freezing and 0.0094 for each watt it keeps, and wets the ground", "[gpu][ground]") {
    @autoreleasepool {
        const test::metal::Operation_stage stage{side, side};
        auto thaw = falling(0, 0, 1);
        thaw.air = 278.15F;
        thaw.sunshine = 500;
        const auto left = settled(stage, asphalt_from_above({.spells = {falling(2, 1, 5), thaw}, .count = 2}, 10));
        CHECK_THAT(mean_of(left, 3U), WithinRel(10 * (10 - 5 * (0.05 * 5 + 0.0094 * 0.1 * 500)), 0.02));
        CHECK_THAT(mean_of(left, 0U), WithinAbs(1.0, 1e-3));
    }
}

}
