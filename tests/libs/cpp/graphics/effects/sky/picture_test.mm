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

#include "data/parameters/vectors.h"
#include "graphics/effects/presets.h"
#include "graphics/effects/sky/air.h"
#include "graphics/effects/sky/picture.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/light/sources.h"
#include "metal/operation.hxx"

namespace effects {

namespace {

using Catch::Matchers::WithinAbs;
using Catch::Matchers::WithinRel;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto luminance(const auto& color) -> double { return (0.2126390 * double{color[0]}) + (0.7151687 * double{color[1]}) + (0.0721923 * double{color[2]}); }

// --- [FIXTURES] ------------------------------------------------------------------------

auto toward(double elevation) -> packed_float3 {
    const auto angle = elevation * std::numbers::pi / 180;
    return {.x = 0, .y = static_cast<float>(std::sin(angle)), .z = static_cast<float>(-std::cos(angle))};
}

auto clear_day(std::uint32_t down, double elevation, const effect_sky_body& body = effect_sky_body_sun) -> effect_sky_scene {
    effect_sky_scene scene{};
    scene.air = effect_sky_air_earth;
    scene.bodies[0] = body;
    scene.count = 1;
    scene.discs = 1;
    scene.samples = 32;
    scene.exposure = 1;
    scene.most = std::numeric_limits<float>::infinity();
    scene.bodies[0].direction = toward(elevation);
    scene.view.camera = {
        .view_to_world = {.rows = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {0, 2, 0, 1}}},
        .lens = {.kind = shading_camera_projection_equirectangular, .width = 2U * down, .height = down, .size = {2 * std::numbers::pi_v<float>, std::numbers::pi_v<float>}}
    };
    scene.view.depth = {.scale = 1, .offset = 0, .empty = std::numeric_limits<float>::infinity(), .reciprocal = 0};
    return scene;
}

auto irradiance(const test::metal::Operation_stage& stage, const effect_sky_scene& scene, std::uint32_t rows, auto facing) -> double {
    const auto [width, height] = stage.size;
    const auto drawn = stage.picture(effect_sky_plan, scene, effect_sky_role_picture);
    return std::ranges::fold_left(std::views::indices(width * rows), 0.0, [&](double held, std::uint32_t at) {
        const auto row = at / width;
        const auto rise = std::numbers::pi * (0.5 - ((row + 0.5) / height));
        return held + luminance(drawn[at]) * facing(at % width, rise) * std::cos(rise) * std::numbers::pi * std::numbers::pi / (height * height);
    });
}

auto sunlight(const effect_sky_scene& scene) -> std::array<double, 3> {
    std::array<shading_light, effect_sky_most_bodies> lamps{};
    REQUIRE(effect_sky_lights_read(&scene, lamps.data(), lamps.size()) == 1U);
    const auto& lamp = lamps.front();
    const auto spread = std::numbers::pi * std::pow(std::sin(double{lamp.angular_radius}), 2.0);
    return {spread * double{lamp.radiance.x}, spread * double{lamp.radiance.y}, spread * double{lamp.radiance.z}};
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("An incomplete light list leaves every lamp untouched", "[sky]") {
    auto scene = clear_day(32U, 50);
    scene.count = 2;
    scene.bodies[1] = scene.bodies[0];
    scene.bodies[1].direction = toward(20);
    std::array<shading_light, 2> lamps{};
    const auto untouched = [](const shading_light& lamp) static { return lamp.angular_radius == 0.0F; };
    CHECK(effect_sky_lights_read(&scene, nullptr, 0U) == 0U);
    CHECK(effect_sky_lights_read(&scene, lamps.data(), lamps.size() - 1U) == 0U);
    CHECK(std::ranges::all_of(lamps, untouched));
    scene.samples = 0;
    CHECK(effect_sky_lights_read(&scene, lamps.data(), lamps.size()) == 0U);
    CHECK(std::ranges::all_of(lamps, untouched));
    scene.samples = 32;
    REQUIRE(effect_sky_lights_read(&scene, lamps.data(), lamps.size()) == 2U);
    CHECK(std::ranges::none_of(lamps, untouched));
    CHECK(lamps[0].center.y > lamps[1].center.y);
}

TEST_CASE("Sunlight comes through the air in the color and strength of its spectrum", "[sky]") {
    struct Seen {
        double elevation;
        double illuminance;
        double u;
        double v;
    };

    const auto expected = GENERATE(Seen{.elevation = 0.5, .illuminance = 4343, .u = 0.3381, .v = 0.5442},
        Seen{.elevation = 6, .illuminance = 41545, .u = 0.2372, .v = 0.5208},
        Seen{.elevation = 60, .illuminance = 112804, .u = 0.2071, .v = 0.4799});
    CAPTURE(expected.elevation);
    auto scene = clear_day(32U, expected.elevation);
    scene.air.matter[2].extinction = 3.996e-6F;
    const auto light = sunlight(scene);
    const auto [red, green, blue] = light;
    const auto x = (0.4123908 * red) + (0.3575843 * green) + (0.1804808 * blue);
    const auto y = luminance(light);
    const auto z = (0.0193308 * red) + (0.1191948 * green) + (0.9505322 * blue);
    CHECK_THAT(y, WithinRel(expected.illuminance, 0.01));
    CHECK_THAT(4 * x / (x + (15 * y) + (3 * z)), WithinAbs(expected.u, 0.003));
    CHECK_THAT(9 * y / (x + (15 * y) + (3 * z)), WithinAbs(expected.v, 0.003));
}

TEST_CASE("A body sends its whole light to an environment drawn in halves that meet across it, however wide it is and from whatever side it is lit", "[gpu][sky]") {
    constexpr std::uint32_t down = 128U;
    const auto angle = GENERATE(0.00465F, 0.3F, 0.7F);
    const auto returning = GENERATE(false, true);
    CAPTURE(angle, returning);
    test::metal::with_stage(down, down, [&](const test::metal::Operation_stage& stage) {
        constexpr effect_sky_body lit{.light = {.x = 1, .y = 1, .z = 1}, .lit = {.x = 1, .y = 0, .z = 0}, .north = {.x = 0, .y = 1, .z = 0}};
        auto scene = clear_day(down, 50, returning ? lit : effect_sky_body_sun);
        scene.air.count = 0;
        scene.air.ground = {};
        const auto body = scene.bodies[0].direction;
        scene.bodies[0].angular_radius = angle;
        const auto view = scene.view;
        const auto arriving = [&](std::uint32_t half) {
            scene.view = shading_camera_part(view, packed_float4{static_cast<float>(half * down), 0, down, down}, down, down);
            return irradiance(stage, scene, down, [&](std::uint32_t column, double rise) {
                const auto turn = 2 * std::numbers::pi * (((column + (half * down) + 0.5) / (2U * down)) - 0.5);
                return std::max(std::sin(rise) * double{body.y} - std::cos(turn) * std::cos(rise) * double{body.z}, 0.0);
            });
        };
        CHECK_THAT(arriving(0U) + arriving(1U), WithinRel(133.0e3, 0.02));
    });
}

TEST_CASE("Sun and sky share the light on level ground as sun photometers find low down and lighting engineers plan by", "[gpu][sky]") {
    constexpr std::uint32_t down = 128U;
    const auto [elevation, share] = GENERATE(table<double, double>({{13.6, 1.45}, {26, 3.13}, {45, 4.84}, {64, 5.85}}));
    CAPTURE(elevation);
    test::metal::with_stage(2U * down, down, [&](const test::metal::Operation_stage& stage) {
        auto scene = clear_day(down, elevation);
        scene.discs = 0;
        const auto sky = irradiance(stage, scene, down / 2U, [](std::uint32_t, double rise) static { return std::sin(rise); });
        const double direct = luminance(sunlight(scene)) * double{scene.bodies[0].direction.y};
        CAPTURE(direct, sky);
        CHECK_THAT(direct / sky, WithinRel(share, 0.15));
    });
}

}
