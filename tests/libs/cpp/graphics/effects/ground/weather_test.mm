#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <initializer_list>
#include <limits>
#include <vector>

#include "graphics/shading/camera.h"
#include "graphics/shading/weather.h"
#include "metal/operation.hxx"

extern "C" {
#include "graphics/effects/ground/weather.h"
}

namespace effects {

using Catch::Matchers::WithinAbs;
using Catch::Matchers::WithinRel;

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr std::uint32_t side = 64;
constexpr shading_weather_spell dry{.wind = {.roughness = 0.03F, .gust_length = 20, .gust_life = 10}, .fall = {.temperature = 262}, .seconds = 3600, .drying = 0.5F, .air = 283};

auto asphalt_from_above(const shading_weather_storm& storm, double hours) -> effect_ground_weather_scene {
    return {
        .time = 3600 * hours,
        .storm = storm,
        .ground =
            {.soil = {.porosity = 0.12F, .depth = 0.006F, .roughness = 0.002F, .hollows = 0.006F, .spacing = 2.5F, .run = 4, .seed = 2},
                .snow = {.density = 100, .repose = {0.6F, 1.0F}, .drift = 3, .melt_height = -100'000, .feather = 1, .color = {.x = 0.9F, .y = 0.9F, .z = 0.9F}},
                .turbidity = 5},
        .view =
            {.camera =
                    {.view_to_world = {.rows = {{1, 0, 0, 0}, {0, 0, -1, 0}, {0, 1, 0, 0}, {0, 20, 0, 1}}},
                        .lens = {.kind = shading_camera_projection_rectilinear, .width = side, .height = side, .size = {1, 1}}},
                .depth = {.scale = 1, .empty = std::numeric_limits<float>::infinity()}},
        .light = {.direction = {.x = 0, .y = 1, .z = 0}, .sun = {.x = 1, .y = 1, .z = 1}, .sky = {.x = 0.3F, .y = 0.3F, .z = 0.3F}},
        .steps = 16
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

TEST_CASE("Snow lies as deep as its water over its density, leaves a wall bare and thaws by the rates of Pellicciotti et al. 2005", "[gpu][ground]") {
    @autoreleasepool {
        const test::metal::Operation_stage stage{side, side};
        auto snow = dry;
        snow.fall.rate = 2;
        snow.fall.frozen = 1;
        snow.seconds = 5 * 3600;
        snow.air = 268;
        auto thaw = dry;
        thaw.air = 278.15F;
        thaw.sunshine = 500;
        const auto after = [&](double hours) { return asphalt_from_above({.spells = {snow, thaw}, .count = 2}, hours); };
        const auto thawed = settled(stage, after(10));
        CHECK_THAT(mean_of(settled(stage, after(5)), 3U), WithinRel(100.0, 0.02));
        CHECK_THAT(mean_of(settled(stage, after(5), {facing(stage, 1.5707963F)}), 3U), WithinAbs(0.0, 1e-3));
        CHECK_THAT(mean_of(thawed, 3U), WithinRel(10 * (10 - 5 * (0.05 * 5 + 0.0094 * 0.1 * 500)), 0.02));
        CHECK_THAT(mean_of(thawed, 0U), WithinAbs(1.0, 1e-3));
    }
}

}
