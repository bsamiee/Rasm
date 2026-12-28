#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <ranges>
#include <span>
#include <string>
#include <vector>

#include "graphics/scheduling/plan.hpp"
#include "metal/image.hpp"

extern "C" {
#include "graphics/effects/water/precipitation.h"
}

namespace effects {

using Catch::Matchers::WithinRel;

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr NSUInteger side = 128;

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

auto mean_cover(const imaging::Image& image, const effect_precipitation_scene& scene, std::vector<test::metal::Texture_binding> textures, std::uint64_t held) -> double {
    const scheduling_request request{.width = side, .height = side, .held = held};
    std::vector<std::max_align_t> storage(effect_precipitation_plan(&scene, &request, nullptr, 0U, nullptr) / sizeof(std::max_align_t) + 1U);
    REQUIRE(effect_precipitation_plan(&scene, &request, storage.data(), storage.size() * sizeof(std::max_align_t), nullptr) > 0U);
    const auto& plan = *static_cast<const scheduling_plan*>(static_cast<const void*>(storage.data()));
    REQUIRE(plan.pass_count == 1U);
    const auto& pass = graphics::scheduling::listed(plan.passes, plan.pass_count).front();
    const auto is_record = [](const scheduling_argument& argument) static { return argument.kind == scheduling_argument_kind_record; };
    auto buffers = graphics::scheduling::listed(pass.arguments, pass.argument_count) | std::views::filter(is_record) | std::views::transform([&](const scheduling_argument& argument) {
        const auto bytes = graphics::scheduling::listed(static_cast<const std::byte*>(argument.bytes), argument.size);
        return test::metal::Buffer_binding{.index = argument.slot, .buffer = imaging::checked(image.gpu.upload(bytes))};
    }) | std::ranges::to<std::vector>();
    const auto drawn = image.pass({.entry = std::string{pass.function}, .buffers = std::move(buffers), .textures = std::move(textures)});
    return std::ranges::fold_left(drawn, 0.0, [](double held_cover, const std::array<float, 4>& texel) static { return held_cover + double{texel[3]}; }) / static_cast<double>(drawn.size());
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Rain hides the share of a view its drops cross, whichever way the eye turns and however long it looks", "[gpu][precipitation]") {
    const auto [turn, rise] = GENERATE(table<float, float>({{0.0F, 0.0F}, {0.78539816F, 0.1F}, {2.0F, 1.2F}}));
    const auto shutter = GENERATE(0.0F, 0.0166667F);
    CAPTURE(turn, rise, shutter);
    imaging::with_image(side, side, [&](const imaging::Image& image) {
        auto scene = rain_seen(turn, rise);
        scene.weather.shutter = shutter;
        const double section = 0.5 * double{shading_weather_extinction(scene.weather.fall)};
        const double reach = double{scene.weather.farthest} - double{scene.weather.nearest};
        CHECK_THAT(mean_cover(image, scene, {}, 0U), WithinRel(1.0 - std::exp(-section * double{scene.weather.count} * reach), 0.08));
    });
}

TEST_CASE("A shower of 8 mm an hour leaves 0.51 of the contrast of a hill 500 m away", "[gpu][precipitation]") {
    imaging::with_image(side, side, [](const imaging::Image& image) static {
        auto scene = rain_seen(0, 0);
        scene.weather.fall.rate = 8;
        scene.weather.count = 1;
        scene.weather.farthest = 2;
        const auto hidden = mean_cover(image, scene, {{.index = 2, .texture = image.solid({500, 0, 0, 1})}}, 1ULL << effect_precipitation_role_depth);
        CHECK_THAT(1.0 - hidden, WithinRel(0.51, 0.03));
    });
}

}
