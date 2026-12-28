#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <flat_map>
#include <limits>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "graphics/effects/sky/air.h"
#include "graphics/effects/sky/chains.hpp"
#include "graphics/effects/sky/clouds.h"
#include "graphics/effects/sky/picture.h"
#include "graphics/effects/sky/soundings.h"
#include "graphics/scheduling/plan.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/values.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/weather.h"
#include "metal/operation.hpp"

namespace effects {

using Catch::Matchers::WithinAbs;
using Catch::Matchers::WithinRel;

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr std::uint32_t width = 64U;
constexpr std::uint32_t height = 32U;

auto overcast() -> effect_cloud_deck {
    return {
        .body = effect_cloud_body_sheet,
        .seed = 3,
        .base_height = 1000,
        .depth = 1000,
        .coverage = 1,
        .sheet = {.cell = 2000, .roll = 1},
        .edge = {.turbulence = 200, .roughness = 1, .interface = 10, .stretch = 1},
        .matter = {.condensate = 1, .water = 1.0e-3F, .diameter = 14.0e-6F, .freezing = 20000, .glaciation = 1000, .crystal = 60.0e-6F}
    };
}

auto painted(effect_cloud_deck deck, const effect_cloud_ink& ink) -> effect_cloud_deck {
    deck.paint = {.look = {.extinction = {8, 8, 8}, .absorbed = 1, .lit = 0.5F}, .inks = {.first = &ink, .count = 1}};
    return deck;
}

auto drawing_of(const effect_cloud_deck& deck) -> effect_cloud_drawing {
    return {.decks = &deck, .count = 1, .samples = 128, .octaves = 3, .shadow_steps = 8, .near_steps = 2, .cells = 32, .share = 1};
}

auto seen_from(const effect_cloud_drawing& drawing, const metal_packed_float4x4& eye, const shading_camera_lens& lens) -> effect_sky_scene {
    effect_sky_scene scene{};
    scene.air = effect_sky_air_earth;
    scene.air.count = 0;
    scene.bodies[0] = effect_sky_body_sun;
    scene.count = 1;
    scene.samples = 1;
    scene.exposure = 1;
    scene.most = std::numeric_limits<float>::infinity();
    scene.view.camera = {.view_to_world = eye, .lens = lens};
    scene.view.depth = {.scale = 1, .offset = 0, .empty = std::numeric_limits<float>::infinity(), .reciprocal = 0};
    scene.clouds = &drawing;
    return scene;
}

auto from_above(const effect_cloud_drawing& drawing, float pixel) -> effect_sky_scene {
    return seen_from(drawing,
        {.rows = {{1, 0, 0, 0}, {0, 0, -1, 0}, {0, 1, 0, 0}, {0, 20000, 0, 1}}},
        {.kind = shading_camera_projection_orthographic, .width = width, .height = height, .size = {pixel * width, pixel * height}});
}

auto covered(const std::vector<std::array<float, 4>>& drawn, std::uint32_t first, std::uint32_t last) -> double {
    const auto inside = std::views::indices(static_cast<std::uint32_t>(drawn.size())) | std::views::filter([&](std::uint32_t at) { return at % width >= first && at % width < last; });
    const auto whole = std::ranges::fold_left(inside, 0.0, [&](double held, std::uint32_t at) { return held + double{drawn[at][3]}; });
    return whole / ((last - first) * height);
}

auto tables(const effect_sky_scene& scene) -> std::flat_map<std::uint32_t, std::uint64_t> {
    const scheduling_request request{.width = width, .height = height};
    const auto size = effect_sky_plan(&scene, &request, nullptr, 0U, nullptr);
    REQUIRE(size > 0U);
    std::vector<std::max_align_t> storage((size + sizeof(std::max_align_t) - 1U) / sizeof(std::max_align_t));
    REQUIRE(effect_sky_plan(&scene, &request, storage.data(), size, nullptr) == size);
    const auto& plan = *static_cast<const scheduling_plan*>(__builtin_assume_aligned(storage.data(), alignof(scheduling_plan)));
    return data::outcomes::borrowed(plan.resources, plan.resource_count)
           | std::views::filter([](const scheduling_resource& kept) static { return kept.source == scheduling_source_prepared; })
           | std::views::transform([](const scheduling_resource& kept) static { return std::pair{kept.role, kept.identity}; })
           | std::ranges::to<std::flat_map<std::uint32_t, std::uint64_t>>();
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Painted cloud keeps its stated color from the ground, from within and along its edge", "[gpu][clouds]") {
    @autoreleasepool {
        constexpr std::array color{0.2F, 0.5F, 0.9F};
        const auto altitude = GENERATE(0.0F, 950.0F, 1500.0F);
        CAPTURE(altitude);
        const effect_cloud_ink ink{.color = {.x = color[0], .y = color[1], .z = color[2]}};
        auto rough = overcast();
        rough.edge.protrusion = 0.2F;
        const auto deck = painted(rough, ink);
        const auto drawing = drawing_of(deck);
        const auto scene = seen_from(drawing,
            {.rows = {{1, 0, 0, 0}, {0, 0, 1, 0}, {0, -1, 0, 0}, {0, altitude, 0, 1}}},
            {.kind = shading_camera_projection_rectilinear, .width = width, .height = height, .size = {0.5F, 0.25F}});
        const auto drawn = test::metal::Operation_stage{width, height}.picture(effect_sky_plan, scene, effect_sky_role_clouds);
        std::ranges::for_each(std::views::indices(drawn.size()), [&](std::size_t at) {
            CAPTURE(at);
            const auto [red, green, blue, opacity] = drawn[at];
            CHECK(opacity > 0.99F);
            CHECK_THAT(red, WithinAbs(double{color[0]} * double{opacity}, 2e-3));
            CHECK_THAT(green, WithinAbs(double{color[1]} * double{opacity}, 2e-3));
            CHECK_THAT(blue, WithinAbs(double{color[2]} * double{opacity}, 2e-3));
        });
    }
}

TEST_CASE("Broken cloud covers its stated share of the ground, with cells wider or narrower than a pixel", "[gpu][clouds]") {
    @autoreleasepool {
        const auto pixel = GENERATE(1000.0F, 8000.0F);
        CAPTURE(pixel);
        const effect_cloud_ink ink{.color = {.x = 1, .y = 1, .z = 1}};
        auto broken = overcast();
        broken.coverage = 0.5F;
        const auto deck = painted(broken, ink);
        const auto drawing = drawing_of(deck);
        const auto drawn = test::metal::Operation_stage{width, height}.picture(effect_sky_plan, from_above(drawing, pixel), effect_sky_role_clouds);
        CHECK_THAT(covered(drawn, 0U, width), WithinAbs(0.5, 0.1));
    }
}

TEST_CASE("Wind carries clouds past a painted clearing and leaves the clearing over its ground", "[gpu][clouds]") {
    @autoreleasepool {
        const effect_cloud_ink ink{.color = {.x = 1, .y = 1, .z = 1}};
        auto deck = painted(overcast(), ink);
        deck.wind = {10, 0};
        const auto chain = following(deck,
            offsetof(effect_cloud_deck, coverage),
            {.shape = field_ramp_shape_linear, .past = field_repeat_held, .basis = field_basis_site, .start = {.x = 500, .y = 0, .z = 0}, .end = {.x = -500, .y = 0, .z = 0}});
        const effect_cloud_following clearing{.chain = chain.data(), .bytes = std::as_bytes(std::span{chain}).size(), .cells = 512U};
        auto drawing = drawing_of(deck);
        drawing.following = &clearing;
        auto scene = from_above(drawing, 500);
        scene.time = GENERATE(0.0F, 700.0F);
        CAPTURE(scene.time);
        const auto drawn = test::metal::Operation_stage{width, height}.picture(effect_sky_plan, scene, effect_sky_role_clouds);
        CHECK(covered(drawn, 0U, 24U) > 0.9);
        CHECK(covered(drawn, 40U, width) < 0.1);
    }
}

TEST_CASE("Tables of a sky and the shade of its clouds outlast an eye that turns and moves less than a cloud, and only those the sun lights change with it", "[clouds]") {
    auto deck = overcast();
    deck.wind = {10, 0};
    deck.edge.boiling = 4;
    const auto drawing = drawing_of(deck);
    auto scene = from_above(drawing, 500);
    scene.air = effect_sky_air_earth;
    const auto held = tables(scene);
    scene.time = 2;
    scene.exposure = 1.0e-5F;
    scene.view.camera.view_to_world = {.rows = {{0, 0, -1, 0}, {0, 1, 0, 0}, {1, 0, 0, 0}, {100, 20000, -100, 1}}};
    CHECK(tables(scene) == held);
    scene.bodies[0].direction = {.x = 1, .y = 1, .z = 0};
    const auto lit = tables(scene);
    const auto kept = std::ranges::count_if(held, [&](const auto& table) { return lit.at(std::get<0>(table)) == std::get<1>(table); });
    CHECK(lit.at(effect_sky_role_air_depth) == held.at(effect_sky_role_air_depth));
    CHECK(lit.at(effect_sky_role_light) != held.at(effect_sky_role_light));
    CHECK(static_cast<std::size_t>(kept) + 2U == held.size());
}

TEST_CASE("A deck stands where Bolton's formula saturates rising air, as high as that stays warmer than the air around it", "[clouds]") {
    constexpr effect_cloud_deck stated{.body = effect_cloud_body_updrafts, .base_height = 700, .depth = 500};
    const auto formed = [&](std::span<const shading_weather_level> air) {
        return effect_cloud_formed(&stated, air.data(), air.size(), static_cast<effect_cloud_derived_flags>(effect_cloud_derived_flags_base | effect_cloud_derived_flags_depth));
    };
    constexpr std::array stormy{
        shading_weather_level{.height = 0, .temperature = 303.15F, .dew_point = 293.15F, .wind = {2, 0, 0}},
        shading_weather_level{.height = 11000, .temperature = 216.65F, .dew_point = 200.0F, .wind = {32, 0, 0}},
        shading_weather_level{.height = 20000, .temperature = 216.65F, .dew_point = 190.0F, .wind = {32, 0, 0}}
    };
    constexpr std::array capped{
        shading_weather_level{.height = 0, .temperature = 295.15F, .dew_point = 287.15F, .wind = {}},
        shading_weather_level{.height = 2000, .temperature = 277.5F, .dew_point = 275.0F, .wind = {}},
        shading_weather_level{.height = 2300, .temperature = 281, .dew_point = 260, .wind = {}},
        shading_weather_level{.height = 11000, .temperature = 220, .dew_point = 200, .wind = {}}
    };
    const double saturated = 56 + (1 / ((1 / (293.15 - 56)) + (std::log(303.15 / 293.15) / 800)));
    const auto storm = formed(stormy);
    CHECK_THAT(double{storm.base_height}, WithinRel((303.15 - saturated) * 1004.0 / 9.80665, 0.05));
    CHECK_THAT(storm.base_height + storm.depth, WithinAbs(12000, 1500));
    CHECK(storm.lean.x == stated.lean.x);
    const auto fair = formed(capped);
    CHECK(fair.base_height + fair.depth <= 2400);
}

}
