#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <initializer_list>
#include <limits>

#include "metal/operation.hpp"

extern "C" {
#include "graphics/effects/water/precipitation.h"
}

namespace effects {

using Catch::Matchers::WithinRel;

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr std::uint32_t side = 128;

auto rain_seen(float turn, float rise) -> effect_precipitation_scene {
    const float across = std::cos(turn);
    const float along = std::sin(turn);
    const float level = std::cos(rise);
    const float upward = std::sin(rise);
    return {
        .weather =
            {.wind = {.velocity = {4, 0, 2}, .roughness = 0.03F, .gustiness = 0, .gust_length = 20, .gust_life = 10, .seed = 1},
                .fall = {.rate = 25, .frozen = 0, .temperature = 270, .mist = 0, .seed = 3},
                .streak = {.longest = 10000, .tail_width = 1, .tail_opacity = 1, .head_opacity = 1, .falloff = 1, .softness = 0},
                .count = 4,
                .width = 1,
                .pace = 1,
                .sway = 0,
                .curtains = 0,
                .ringing = 0,
                .tint = {1, 1, 1},
                .light = 0,
                .nearest = 1,
                .farthest = 41,
                .shutter = 0,
                .aperture = 0,
                .focus = 10,
                .sheets = 3},
        .time = 100'000.25,
        .travel = {},
        .view =
            {.camera =
                    {.view_to_world = {.rows = {{across, 0, -along, 0}, {-upward * along, level, -upward * across, 0}, {level * along, -upward, level * across, 0}, {30, 50, -20, 1}}},
                        .lens = {.kind = metal_projection_code_rectilinear, .width = side, .height = side, .size = {0.4F, 0.4F}}},
                .depth = {.scale = 1, .offset = 0, .empty = std::numeric_limits<float>::infinity(), .reciprocal = 0},
                .jitter = {}},
        .part = {},
        .shelter = {},
        .surroundings = {},
        .lamps = nullptr,
        .lamp_count = 0,
        .encoding = metal_display_encoding_linear_srgb
    };
}

auto mean_cover(const effect_precipitation_scene& scene, const test::metal::Operation_stage& stage, std::initializer_list<test::metal::Supplied> supplied = {}) -> double {
    const auto pixels = stage.picture(effect_precipitation_plan, scene, effect_precipitation_role_picture, supplied);
    return std::ranges::fold_left(pixels, 0.0, [](double sum, const std::array<float, 4>& texel) static { return sum + double{texel[3]}; }) / static_cast<double>(pixels.size());
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Rain hides the share of a view its drops cross, whichever way the eye turns and however long it looks", "[gpu][precipitation]") {
    const auto [turn, rise] = GENERATE(table<float, float>({{0.0F, 0.0F}, {0.78539816F, 0.1F}, {2.0F, 1.2F}}));
    const auto shutter = GENERATE(0.0F, 0.0166667F);
    CAPTURE(turn, rise, shutter);
    @autoreleasepool {
        auto scene = rain_seen(turn, rise);
        scene.weather.shutter = shutter;
        const double section = 0.5 * double{shading_weather_extinction(scene.weather.fall)};
        const double reach = double{scene.weather.farthest} - double{scene.weather.nearest};
        CHECK_THAT(mean_cover(scene, {side, side}), WithinRel(1.0 - std::exp(-section * double{scene.weather.count} * reach), 0.08));
    }
}

TEST_CASE("A shower of 8 mm an hour leaves 0.51 of the contrast of a hill 500 m away", "[gpu][precipitation]") {
    @autoreleasepool {
        const test::metal::Operation_stage stage{side, side};
        auto scene = rain_seen(0, 0);
        scene.weather.fall.rate = 8;
        scene.weather.count = 1;
        scene.weather.farthest = 2;
        const auto hill = stage.plane([](std::uint32_t, std::uint32_t) static { return std::array{500.0F, 0.0F, 0.0F, 1.0F}; });
        CHECK_THAT(1.0 - mean_cover(scene, stage, {{.role = effect_precipitation_role_depth, .object = hill}}), WithinRel(0.51, 0.03));
    }
}

TEST_CASE("Clear drops and flakes before an even wall send on its light and leave it even", "[gpu][precipitation]") {
    const auto frozen = GENERATE(0.0F, 1.0F);
    CAPTURE(frozen);
    @autoreleasepool {
        const test::metal::Operation_stage stage{side, side};
        auto scene = rain_seen(0, 0);
        scene.weather.fall.frozen = frozen;
        scene.weather.fall.mist = 0.01F;
        const auto wall = stage.plane([](std::uint32_t, std::uint32_t) static { return std::array{0.4F, 0.2F, 0.1F, 1.0F}; });
        const auto seen = stage.picture(effect_precipitation_plan, scene, effect_precipitation_role_picture, {{.role = effect_precipitation_role_scene, .object = wall}});
        CHECK(std::ranges::all_of(seen, [](const std::array<float, 4>& texel) static { return std::abs(texel[0] - 0.4F) < 1e-3F && std::abs(texel[2] - 0.1F) < 1e-3F && texel[3] == 1.0F; }));
    }
}

}
