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
#include <numbers>
#include <ranges>
#include <utility>
#include <vector>

#include "graphics/effects/sky/air.h"
#include "graphics/effects/sky/picture.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/camera.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/light/sources.h"
#include "metal/operation.hpp"

namespace effects {

using Catch::Matchers::WithinAbs;
using Catch::Matchers::WithinRel;

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr std::uint32_t width = 64U;
constexpr std::uint32_t height = 32U;

auto toward(double elevation) -> packed_float3 {
    const auto angle = elevation * std::numbers::pi / 180;
    return {.x = 0, .y = static_cast<float>(std::sin(angle)), .z = static_cast<float>(-std::cos(angle))};
}

auto clear_day(std::uint32_t across, std::uint32_t down) -> effect_sky_scene {
    effect_sky_scene scene{};
    scene.air = effect_sky_air_earth;
    scene.bodies[0] = effect_sky_body_sun;
    scene.count = 1;
    scene.discs = 1;
    scene.samples = 32;
    scene.exposure = 1;
    scene.most = std::numeric_limits<float>::infinity();
    scene.bodies[0].direction = toward(30);
    scene.view.camera = {.view_to_world = {.rows = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {0, 2, 0, 1}}}, .lens = {.kind = metal_projection_code_equirectangular, .width = across, .height = down}};
    scene.view.depth = {.scale = 1, .offset = 0, .empty = std::numeric_limits<float>::infinity(), .reciprocal = 0};
    return scene;
}

auto luminance(const auto& color) -> double { return (0.2126 * double{color[0]}) + (0.7152 * double{color[1]}) + (0.0722 * double{color[2]}); }

auto tables(const effect_sky_scene& scene) -> std::flat_map<std::uint32_t, std::uint64_t> {
    const scheduling_request request{.width = width, .height = height};
    const auto size = effect_sky_plan(&scene, &request, nullptr, 0U, nullptr);
    REQUIRE(size > 0U);
    std::vector<std::max_align_t> storage((size + sizeof(std::max_align_t) - 1U) / sizeof(std::max_align_t));
    REQUIRE(effect_sky_plan(&scene, &request, storage.data(), size, nullptr) == size);
    const auto& plan = *static_cast<const scheduling_plan*>(static_cast<const void*>(storage.data()));
    return graphics::scheduling::listed(plan.resources, plan.resource_count)
           | std::views::filter([](const scheduling_resource& held) static { return held.source == scheduling_source_prepared; })
           | std::views::transform([](const scheduling_resource& held) static { return std::pair{held.role, held.identity}; })
           | std::ranges::to<std::flat_map<std::uint32_t, std::uint64_t>>();
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Sunlight comes through the air in the color and strength of its spectrum", "[sky]") {
    struct Seen {
        double elevation;
        double illuminance;
        double u;
        double v;
    };

    const auto expected = GENERATE(Seen{0.5, 4343, 0.3381, 0.5442}, Seen{6, 41545, 0.2372, 0.5208}, Seen{60, 112804, 0.2071, 0.4799});
    CAPTURE(expected.elevation);
    auto scene = clear_day(width, height);
    scene.bodies[0].direction = toward(expected.elevation);
    std::array<metal_light, effect_sky_most_bodies> lamps{};
    REQUIRE(effect_sky_lights_read(&scene, lamps.data()) == 1U);
    const auto spread = std::numbers::pi * std::pow(std::sin(double{lamps[0].angular_radius}), 2.0);
    const auto [red, green, blue] = std::array{spread * double{lamps[0].radiance.x}, spread * double{lamps[0].radiance.y}, spread * double{lamps[0].radiance.z}};
    const auto x = (0.4123908 * red) + (0.3575843 * green) + (0.1804808 * blue);
    const auto y = (0.2126390 * red) + (0.7151687 * green) + (0.0721923 * blue);
    const auto z = (0.0193308 * red) + (0.1191948 * green) + (0.9505322 * blue);
    CHECK_THAT(y, WithinRel(expected.illuminance, 0.01));
    CHECK_THAT(4 * x / (x + (15 * y) + (3 * z)), WithinAbs(expected.u, 0.003));
    CHECK_THAT(9 * y / (x + (15 * y) + (3 * z)), WithinAbs(expected.v, 0.003));
}

TEST_CASE("A body in an environment sends the light of the sun above the air, whatever angle it covers", "[gpu][sky]") {
    @autoreleasepool {
        constexpr std::uint32_t across = 256U;
        constexpr std::uint32_t down = 128U;
        const auto angle = GENERATE(0.00465F, 0.3F, 0.7F);
        CAPTURE(angle);
        auto scene = clear_day(across, down);
        scene.air.count = 0;
        scene.air.ground = {};
        scene.bodies[0].angular_radius = angle;
        scene.bodies[0].direction = toward(50);
        const auto body = scene.bodies[0].direction;
        const test::metal::Operation_stage stage{across, down};
        const auto drawn = stage.picture(effect_sky_plan, scene, effect_sky_role_picture);
        const auto arriving = std::ranges::fold_left(std::views::indices(across * down), 0.0, [&](double held, std::uint32_t at) {
            const auto column = at % across;
            const auto row = at / across;
            const auto turn = 2 * std::numbers::pi * (((column + 0.5) / across) - 0.5);
            const auto rise = std::numbers::pi * (0.5 - ((row + 0.5) / down));
            const auto facing = (std::sin(rise) * double{body.y}) - (std::cos(turn) * std::cos(rise) * double{body.z});
            return held + (luminance(drawn[at]) * std::max(facing, 0.0) * std::cos(rise) * 2 * std::numbers::pi * std::numbers::pi / (across * down));
        });
        CHECK_THAT(arriving, WithinRel(133.0e3, 0.015));
    }
}

TEST_CASE("A sky is encoded once, alone and behind a scene", "[gpu][sky]") {
    @autoreleasepool {
        auto scene = clear_day(width, height);
        scene.discs = 0;
        scene.exposure = 1.0e-4F;
        const test::metal::Operation_stage stage{width, height};
        const auto linear = stage.picture(effect_sky_plan, scene, effect_sky_role_picture);
        scene.encoding.transfer = shading_color_transfer_srgb;
        const auto nothing = stage.plane([](std::uint32_t, std::uint32_t) static -> std::array<float, 4> { return {}; });
        const std::array encoded{
            stage.picture(effect_sky_plan, scene, effect_sky_role_picture), stage.picture(effect_sky_plan, scene, effect_sky_role_picture, {{.role = effect_sky_role_scene, .object = nothing}})
        };
        std::ranges::for_each(std::views::cartesian_product(std::views::indices(encoded.size()), std::views::indices(linear.size())), [&](const auto& place) {
            const auto [route, at] = place;
            const auto light = double{linear[at][1]};
            CAPTURE(route, at, light);
            CHECK_THAT(double{encoded.at(route)[at][1]}, WithinAbs(light > 0.0031308 ? (1.055 * std::pow(light, 1 / 2.4)) - 0.055 : 12.92 * light, 2e-3));
        });
    }
}

TEST_CASE("Pieces of a whole sky meet, with the sun across their edge", "[gpu][sky]") {
    @autoreleasepool {
        auto scene = clear_day(width, height);
        scene.exposure = 1.0e-4F;
        const auto whole = test::metal::Operation_stage{width, height}.picture(effect_sky_plan, scene, effect_sky_role_picture);
        const auto half = GENERATE(0U, 1U);
        CAPTURE(half);
        scene.part = {static_cast<float>(half * height), 0, height, height};
        const auto piece = test::metal::Operation_stage{height, height}.picture(effect_sky_plan, scene, effect_sky_role_picture);
        std::ranges::for_each(std::views::indices(height * height), [&](std::uint32_t at) {
            CAPTURE(at);
            CHECK_THAT(piece[at][1], WithinRel(whole[(at / height * width) + (half * height) + (at % height)][1], 1.0e-5F));
        });
    }
}

TEST_CASE("Thin fog takes its whole share of light in any number of steps", "[gpu][sky]") {
    @autoreleasepool {
        constexpr auto altitude = 60.0F;
        auto scene = clear_day(width, height);
        scene.air.matter[0] = effect_sky_matter_fog;
        scene.air.matter[0].extinction = 0.2F;
        scene.air.matter[0].height = 2;
        scene.air.matter[0].thickness = 0.5F;
        scene.air.count = 1;
        scene.samples = GENERATE(4U, 32U);
        CAPTURE(scene.samples);
        scene.view.camera = {
            .view_to_world = {.rows = {{1, 0, 0, 0}, {0, 0, -1, 0}, {0, 1, 0, 0}, {0, altitude, 0, 1}}},
            .lens = {.kind = metal_projection_code_rectilinear, .width = width, .height = height, .size = {0.02F, 0.01F}}
        };
        const test::metal::Operation_stage stage{width, height};
        const auto depth = stage.plane([](std::uint32_t, std::uint32_t) static -> std::array<float, 4> { return {altitude, 0, 0, 0}; });
        const auto passed = stage.picture(effect_sky_plan, scene, effect_sky_role_transmission, {{.role = effect_sky_role_depth, .object = depth}});
        CHECK_THAT(double{passed[(height / 2U * width) + (width / 2U)][1]}, WithinRel(std::exp(-0.2 * 2.5), 0.01));
    }
}

TEST_CASE("A camera that turns or moves over the ground keeps the tables of a sky", "[sky]") {
    const auto scene = clear_day(width, height);
    const auto held = tables(scene);
    REQUIRE(held.contains(effect_sky_role_air_depth));
    REQUIRE(held.contains(effect_sky_role_light));
    auto turned = scene;
    turned.view.camera.view_to_world = {.rows = {{0, 0, -1, 0}, {0, 1, 0, 0}, {1, 0, 0, 0}, {500, 2, -300, 1}}};
    turned.exposure = 1.0e-5F;
    CHECK(tables(turned) == held);
    auto risen = scene;
    risen.bodies[0].direction = toward(31);
    CHECK(tables(risen).at(effect_sky_role_air_depth) == held.at(effect_sky_role_air_depth));
    CHECK(tables(risen).at(effect_sky_role_light) != held.at(effect_sky_role_light));
}

}
