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

#include "graphics/effects/sky/clouds.h"
#include "graphics/effects/sky/picture.h"
#include "graphics/effects/sky/soundings.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/camera.h"
#include "graphics/shading/fields/lowering.h"
#include "graphics/shading/fields/values.h"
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

auto shades(const effect_sky_scene& scene) -> std::flat_map<std::uint32_t, std::uint64_t> {
    const scheduling_request request{.width = width, .height = height, .wanted = 1ULL << effect_sky_role_clouds};
    const auto size = effect_sky_plan(&scene, &request, nullptr, 0U, nullptr);
    REQUIRE(size > 0U);
    std::vector<std::max_align_t> storage((size + sizeof(std::max_align_t) - 1U) / sizeof(std::max_align_t));
    REQUIRE(effect_sky_plan(&scene, &request, storage.data(), size, nullptr) == size);
    const auto& plan = *static_cast<const scheduling_plan*>(__builtin_assume_aligned(storage.data(), alignof(scheduling_plan)));
    return graphics::scheduling::listed(plan.resources, plan.resource_count)
           | std::views::filter([](const scheduling_resource& kept) static { return kept.source == scheduling_source_prepared && kept.kind == scheduling_resource_kind_volume; })
           | std::views::transform([](const scheduling_resource& kept) static { return std::pair{kept.role, kept.identity}; })
           | std::ranges::to<std::flat_map<std::uint32_t, std::uint64_t>>();
}

auto valley(effect_cloud_deck& deck) -> std::vector<std::byte> {
    const field_ramp across{.shape = field_ramp_shape_linear, .past = field_repeat_held, .basis = field_basis_site, .start = {.x = -500, .y = 0, .z = 0}, .end = {.x = 500, .y = 0, .z = 0}};
    const field_node node{.type = field_kind_ramp, .control_count = 0U, .record = &across, .controls = nullptr};
    constexpr std::array knots{field_knot{.at = 0, .value = {1, 1, 1, 1}}, field_knot{.at = 1, .value = {0, 0, 0, 0}}};
    const field_control control{
        .response = {.knots = {.first = knots.data(), .count = knots.size(), .offset = 0U}, .blend = field_blend_linear, .measure = field_measure_value},
        .field = 1U,
        .lane = field_lane_y,
        .reach = field_reach_texel,
        .offset = offsetof(effect_cloud_deck, coverage),
        .lanes = 1U,
        .scalar = parameter_scalar_float32,
        .rows = 0U,
        .row = 0U
    };
    const field_graph graph{.fields = &node, .field_count = 1U, .controls = &control, .control_count = 1U};
    const auto lowered = [&](std::span<std::byte> room) {
        const field_storage storage{.record = &deck, .bytes = room.empty() ? nullptr : room.data(), .capacity = room.size()};
        const auto found = field_graph_lower(&graph, &storage);
        REQUIRE(found.refusal == field_refusal_none);
        return std::size_t{found.bytes};
    };
    std::vector<std::byte> chain(lowered({}));
    lowered(chain);
    return chain;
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
        const auto chain = valley(deck);
        const effect_cloud_following following{.chain = chain.data(), .bytes = chain.size(), .cells = 512U};
        auto drawing = drawing_of(deck);
        drawing.following = &following;
        auto scene = from_above(drawing, 500);
        scene.time = GENERATE(0.0F, 700.0F);
        CAPTURE(scene.time);
        const auto drawn = test::metal::Operation_stage{width, height}.picture(effect_sky_plan, scene, effect_sky_role_clouds);
        CHECK(covered(drawn, 0U, 24U) > 0.9);
        CHECK(covered(drawn, 40U, width) < 0.1);
    }
}

TEST_CASE("Shade of a deck is kept while the eye moves less than a cloud and the clock runs", "[clouds]") {
    auto deck = overcast();
    deck.wind = {10, 0};
    deck.edge.boiling = 4;
    const auto drawing = drawing_of(deck);
    auto scene = from_above(drawing, 500);
    const auto held = shades(scene);
    REQUIRE(held.size() == 1U);
    scene.time = 2;
    scene.view.camera.view_to_world.rows[3] = {100, 19950, -100, 1};
    CHECK(shades(scene) == held);
    scene.bodies[0].direction = {.x = 1, .y = 1, .z = 0};
    CHECK(shades(scene) != held);
}

TEST_CASE("A deck stands where a sounding lets air rise, and keeps every number the author holds", "[clouds]") {
    constexpr std::array air{
        shading_weather_level{.height = 0, .temperature = 303.15F, .dew_point = 293.15F, .wind = {2, 0, 0}},
        shading_weather_level{.height = 11000, .temperature = 216.65F, .dew_point = 200.0F, .wind = {32, 0, 0}},
        shading_weather_level{.height = 20000, .temperature = 216.65F, .dew_point = 190.0F, .wind = {32, 0, 0}}
    };
    constexpr auto placed = static_cast<effect_cloud_derived_flags>(effect_cloud_derived_flags_base | effect_cloud_derived_flags_depth);
    auto stated = overcast();
    stated.body = effect_cloud_body_updrafts;
    stated.base_height = 700;
    stated.depth = 500;
    stated.updrafts = {.spacing = 4000, .radius = 900};
    const double saturated = 56 + 1 / (1 / (293.15 - 56) + std::log(303.15 / 293.15) / 800);
    const auto formed = effect_cloud_formed(&stated, air.data(), air.size(), placed);
    CHECK_THAT(double{formed.base_height}, WithinRel((303.15 - saturated) * 1004.0 / 9.80665, 0.05));
    CHECK_THAT(formed.base_height + formed.depth, WithinAbs(12000, 1500));
    CHECK(formed.lean.x == stated.lean.x);
    constexpr std::array capped{
        shading_weather_level{.height = 0, .temperature = 295.15F, .dew_point = 287.15F, .wind = {}},
        shading_weather_level{.height = 2000, .temperature = 277.5F, .dew_point = 275.0F, .wind = {}},
        shading_weather_level{.height = 2300, .temperature = 281, .dew_point = 260, .wind = {}},
        shading_weather_level{.height = 11000, .temperature = 220, .dew_point = 200, .wind = {}}
    };
    const auto fair = effect_cloud_formed(&stated, capped.data(), capped.size(), placed);
    CHECK(fair.base_height + fair.depth <= 2400);
    const auto kept = effect_cloud_formed(&stated, air.data(), air.size(), effect_cloud_derived_flags_none);
    CHECK(kept.base_height == 700);
    CHECK(kept.depth == 500);
}

}
