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

using Catch::Matchers::WithinAbs;
using Catch::Matchers::WithinRel;

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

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
    scene.view.camera = {
        .view_to_world = {.rows = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {0, 2, 0, 1}}},
        .lens = {.kind = shading_camera_projection_equirectangular, .width = across, .height = down, .size = {2 * std::numbers::pi_v<float>, std::numbers::pi_v<float>}}
    };
    scene.view.depth = {.scale = 1, .offset = 0, .empty = std::numeric_limits<float>::infinity(), .reciprocal = 0};
    return scene;
}

auto luminance(const auto& color) -> double { return (0.2126390 * double{color[0]}) + (0.7151687 * double{color[1]}) + (0.0721923 * double{color[2]}); }

auto sunlight(const effect_sky_scene& scene) -> std::array<double, 3> {
    std::array<shading_light, effect_sky_most_bodies> lamps{};
    REQUIRE(effect_sky_lights_read(&scene, lamps.data()) == 1U);
    const auto& lamp = lamps.front();
    const auto spread = std::numbers::pi * std::pow(std::sin(double{lamp.angular_radius}), 2.0);
    return {spread * double{lamp.radiance.x}, spread * double{lamp.radiance.y}, spread * double{lamp.radiance.z}};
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

    const auto expected = GENERATE(Seen{.elevation = 0.5, .illuminance = 4343, .u = 0.3381, .v = 0.5442},
        Seen{.elevation = 6, .illuminance = 41545, .u = 0.2372, .v = 0.5208},
        Seen{.elevation = 60, .illuminance = 112804, .u = 0.2071, .v = 0.4799});
    CAPTURE(expected.elevation);
    auto scene = clear_day(64U, 32U);
    scene.bodies[0].direction = toward(expected.elevation);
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
    @autoreleasepool {
        constexpr std::uint32_t down = 128U;
        constexpr std::uint32_t across = 2U * down;
        const auto angle = GENERATE(0.00465F, 0.3F, 0.7F);
        const auto returning = GENERATE(false, true);
        CAPTURE(angle, returning);
        auto scene = clear_day(across, down);
        scene.air.count = 0;
        scene.air.ground = {};
        const auto body = toward(50);
        const effect_sky_body lit{.direction = body, .angular_radius = angle, .light = {.x = 1, .y = 1, .z = 1}, .lit = {.x = 1, .y = 0, .z = 0}, .north = {.x = 0, .y = 1, .z = 0}};
        scene.bodies[0] = returning ? lit : effect_sky_body_sun;
        scene.bodies[0].direction = body;
        scene.bodies[0].angular_radius = angle;
        const auto view = scene.view;
        const test::metal::Operation_stage stage{down, down};
        const auto arriving = [&](std::uint32_t half) {
            scene.view = shading_camera_part(view, packed_float4{static_cast<float>(half * down), 0, down, down}, down, down);
            const auto drawn = stage.picture(effect_sky_plan, scene, effect_sky_role_picture);
            return std::ranges::fold_left(std::views::indices(down * down), 0.0, [&](double held, std::uint32_t at) {
                const auto row = at / down;
                const auto turn = 2 * std::numbers::pi * ((((at % down) + (half * down) + 0.5) / across) - 0.5);
                const auto rise = std::numbers::pi * (0.5 - ((row + 0.5) / down));
                const auto facing = (std::sin(rise) * double{body.y}) - (std::cos(turn) * std::cos(rise) * double{body.z});
                return held + (luminance(drawn[at]) * std::max(facing, 0.0) * std::cos(rise) * 2 * std::numbers::pi * std::numbers::pi / (across * down));
            });
        };
        CHECK_THAT(arriving(0U) + arriving(1U), WithinRel(133.0e3, 0.02));
    }
}

TEST_CASE("Sun and sky share the light on level ground as sun photometers find low down and lighting engineers plan by", "[gpu][sky]") {
    @autoreleasepool {
        constexpr std::uint32_t across = 256U;
        constexpr std::uint32_t down = 128U;

        struct Day {
            double elevation;
            double share;
        };

        const auto day = GENERATE(Day{.elevation = 13.6, .share = 1.45}, Day{.elevation = 26, .share = 3.13}, Day{.elevation = 45, .share = 4.84}, Day{.elevation = 64, .share = 5.85});
        CAPTURE(day.elevation);
        auto scene = clear_day(across, down);
        scene.discs = 0;
        scene.bodies[0].direction = toward(day.elevation);
        const auto drawn = test::metal::Operation_stage{across, down}.picture(effect_sky_plan, scene, effect_sky_role_picture);
        const auto sky = std::ranges::fold_left(std::views::indices(across * down / 2U), 0.0, [&](double held, std::uint32_t at) {
            const auto row = at / across;
            const auto rise = std::numbers::pi * (0.5 - ((row + 0.5) / down));
            return held + (luminance(drawn[at]) * std::sin(rise) * std::cos(rise) * 2 * std::numbers::pi * std::numbers::pi / (across * down));
        });
        const double direct = luminance(sunlight(scene)) * double{scene.bodies[0].direction.y};
        CAPTURE(direct, sky);
        CHECK_THAT(direct / sky, WithinRel(day.share, 0.15));
    }
}

}
