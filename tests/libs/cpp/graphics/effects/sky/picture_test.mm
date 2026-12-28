#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <numbers>
#include <ranges>

#include "graphics/effects/sky/air.h"
#include "graphics/effects/sky/chains.hpp"
#include "graphics/effects/sky/clouds.h"
#include "graphics/effects/sky/fog.h"
#include "graphics/effects/sky/picture.h"
#include "graphics/effects/sky/presets.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/values.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/primitives.h"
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
    scene.view.camera = {
        .view_to_world = {.rows = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {0, 2, 0, 1}}},
        .lens = {.kind = shading_camera_projection_equirectangular, .width = across, .height = down, .size = {2 * std::numbers::pi_v<float>, std::numbers::pi_v<float>}}
    };
    scene.view.depth = {.scale = 1, .offset = 0, .empty = std::numeric_limits<float>::infinity(), .reciprocal = 0};
    return scene;
}

auto even_fog() -> effect_sky_fog {
    return {.paint = {.extinction = {-1, -1, -1}, .absorbed = 1}, .extinction = 1, .height = std::numeric_limits<float>::infinity(), .thickness = 1, .samples = 8, .colors = 1};
}

auto luminance(const auto& color) -> double { return (0.2126390 * double{color[0]}) + (0.7151687 * double{color[1]}) + (0.0721923 * double{color[2]}); }

auto sunlight(const effect_sky_scene& scene) -> std::array<double, 3> {
    std::array<metal_light, effect_sky_most_bodies> lamps{};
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

    const auto expected = GENERATE(Seen{0.5, 4343, 0.3381, 0.5442}, Seen{6, 41545, 0.2372, 0.5208}, Seen{60, 112804, 0.2071, 0.4799});
    CAPTURE(expected.elevation);
    auto scene = clear_day(width, height);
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
            scene.view = shading_camera_part(view, {static_cast<float>(half * down), 0, down, down}, down, down);
            const auto drawn = stage.picture(effect_sky_plan, scene, effect_sky_role_picture);
            return std::ranges::fold_left(std::views::indices(down * down), 0.0, [&](double held, std::uint32_t at) {
                const auto turn = 2 * std::numbers::pi * ((((at % down) + (half * down) + 0.5) / across) - 0.5);
                const auto rise = std::numbers::pi * (0.5 - (((at / down) + 0.5) / down));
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

        const auto day = GENERATE(Day{13.6, 1.45}, Day{26, 3.13}, Day{45, 4.84}, Day{64, 5.85});
        CAPTURE(day.elevation);
        auto scene = clear_day(across, down);
        scene.discs = 0;
        scene.bodies[0].direction = toward(day.elevation);
        const auto drawn = test::metal::Operation_stage{across, down}.picture(effect_sky_plan, scene, effect_sky_role_picture);
        const auto sky = std::ranges::fold_left(std::views::indices(across * down / 2U), 0.0, [&](double held, std::uint32_t at) {
            const auto rise = std::numbers::pi * (0.5 - (((at / across) + 0.5) / down));
            return held + (luminance(drawn[at]) * std::sin(rise) * std::cos(rise) * 2 * std::numbers::pi * std::numbers::pi / (across * down));
        });
        CHECK_THAT(luminance(sunlight(scene)) * double{scene.bodies[0].direction.y} / sky, WithinRel(day.share, 0.15));
    }
}

TEST_CASE("Fog far thinner than a step takes its whole share of light", "[gpu][sky]") {
    @autoreleasepool {
        constexpr auto altitude = 60.0F;
        auto scene = clear_day(width, height);
        scene.air.matter[0] = effect_sky_matter_fog;
        scene.air.matter[0].extinction = 0.2F;
        scene.air.matter[0].height = 2;
        scene.air.matter[0].thickness = 0.5F;
        scene.air.count = 1;
        scene.samples = 4;
        scene.view.camera = {
            .view_to_world = {.rows = {{1, 0, 0, 0}, {0, 0, -1, 0}, {0, 1, 0, 0}, {0, altitude, 0, 1}}},
            .lens = {.kind = shading_camera_projection_rectilinear, .width = width, .height = height, .size = {0.02F, 0.01F}}
        };
        const test::metal::Operation_stage stage{width, height};
        const auto depth = stage.plane([](std::uint32_t, std::uint32_t) static -> std::array<float, 4> { return {altitude, 0, 0, 0}; });
        const auto passed = stage.picture(effect_sky_plan, scene, effect_sky_role_transmission, {{.role = effect_sky_role_depth, .object = depth}});
        CHECK_THAT(double{passed[(height / 2U * width) + (width / 2U)][1]}, WithinRel(std::exp(-0.2 * 2.5), 0.01));
    }
}

TEST_CASE("Painted fog is as thick as its field says over the picture or the ground, between its start and its end alone", "[gpu][sky]") {
    struct Followed {
        field_basis basis;
        float start;
        float end;
    };

    @autoreleasepool {
        constexpr std::uint32_t pixels = 5U;
        constexpr auto eye = 4.0F;
        constexpr std::array tint{1.0F, 0.25F, 0.5F, 1.0F};
        const auto [basis, start, end] = GENERATE(Followed{field_basis_frame, 0.1F, 0.9F}, Followed{field_basis_site, 2, 6});
        const auto distance = GENERATE(1.0F, 3.0F, 5.0F);
        CAPTURE(basis, distance);
        auto fog = even_fog();
        fog.start = 2;
        fog.cutoff = 4;
        fog.travel = {.x = -eye, .y = 0, .z = 0};
        const auto chain = following(fog,
            offsetof(effect_sky_fog, extinction),
            {.shape = field_ramp_shape_linear, .past = field_repeat_continued, .basis = basis, .start = {.x = start, .y = 0, .z = 0}, .end = {.x = end, .y = 0, .z = 0}});
        fog.fields = chain.data();
        auto scene = clear_day(pixels, 1U);
        scene.air.count = 0;
        scene.count = 0;
        scene.view.camera = {
            .view_to_world = {.rows = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {eye, 0, 0, 1}}},
            .lens = {.kind = shading_camera_projection_orthographic, .width = pixels, .height = 1U, .size = {pixels, 1}}
        };
        scene.fogs = &fog;
        scene.fog_count = 1;
        const test::metal::Operation_stage stage{pixels, 1U};
        const auto colors = stage.plane([&](std::uint32_t, std::uint32_t) { return tint; });
        const auto depth = stage.plane([distance](std::uint32_t, std::uint32_t) { return std::array{distance, 0.0F, 0.0F, 1.0F}; });
        const auto drawn =
            stage.picture(effect_sky_plan, scene, effect_sky_role_picture, {{.role = effect_sky_role_depth, .object = depth}, {.role = effect_sky_role_cloud_textures, .object = colors}});
        std::ranges::for_each(std::views::indices(pixels), [&](std::uint32_t x) {
            CAPTURE(x);
            const auto taken = -std::expm1(-double(x) / (pixels - 1U) * (std::clamp(double{distance}, 2.0, 4.0) - 2.0));
            std::ranges::for_each(std::views::zip(tint, drawn[x]), [&](const auto& lane) { CHECK_THAT(double{std::get<1>(lane)}, WithinAbs(taken * double{std::get<0>(lane)}, 1e-3)); });
        });
    }
}

TEST_CASE("Fog lies over a scene without depth, that over the clouds and those over a sky drawn or given, and the whole is encoded once", "[gpu][sky]") {
    @autoreleasepool {
        constexpr std::array standing{0.1F, 0.2F, 0.3F, 0.5F};
        constexpr std::array cloudy{0.3F, 0.1F, 0.2F, 0.6F};
        constexpr std::array dusky{0.4F, 0.9F, 0.7F, 1.0F};
        constexpr std::array foggy{0.5F, 0.8F, 0.1F, 1.0F};
        const effect_cloud_deck deck{
            .body = effect_cloud_body_sheet,
            .depth = 1000,
            .sheet = {.cell = 2000, .roll = 1},
            .edge = {.turbulence = 200, .interface = 10, .stretch = 1},
            .matter = {.diameter = 14.0e-6F, .crystal = 60.0e-6F}
        };
        const effect_cloud_drawing clouds{.decks = &deck, .count = 1, .samples = 1, .shadow_steps = 1, .near_steps = 1, .cells = 8, .share = 1};
        auto half = even_fog();
        half.extinction = std::numbers::ln2_v<float>;
        half.cutoff = 1;
        auto scene = clear_day(width, height);
        scene.discs = 0;
        scene.exposure = 1.0e-4F;
        const test::metal::Operation_stage stage{width, height};
        const auto painted = [&](std::uint32_t role, const std::array<float, 4>& color) {
            return test::metal::Supplied{.role = role, .object = stage.plane([&color](std::uint32_t, std::uint32_t) { return color; })};
        };
        const auto before = painted(effect_sky_role_scene, standing);
        const auto between = painted(effect_sky_role_clouds, cloudy);
        const auto linear = stage.picture(effect_sky_plan, scene, effect_sky_role_picture);
        scene.encoding.transfer = shading_color_transfer_srgb;
        const auto alone = stage.picture(effect_sky_plan, scene, effect_sky_role_picture);
        scene.clouds = &clouds;
        const auto joined = stage.picture(effect_sky_plan, scene, effect_sky_role_picture, {before, between});
        scene.fogs = &half;
        scene.fog_count = 1;
        const auto fogged = stage.picture(effect_sky_plan, scene, effect_sky_role_picture, {before, between, painted(effect_sky_role_sky, dusky), painted(effect_sky_role_cloud_textures, foggy)});
        const auto encoded = [](double light) static { return light > 0.0031308 ? (1.055 * std::pow(light, 1 / 2.4)) - 0.055 : 12.92 * light; };
        const auto laid = [&](double sky) { return double{standing[1]} + (0.5 * (double{cloudy[1]} + (0.4 * sky))); };
        std::ranges::for_each(std::views::zip(linear, alone, joined, fogged), [&](const auto& texel) {
            const auto light = double{std::get<0>(texel)[1]};
            CAPTURE(light);
            CHECK_THAT(double{std::get<1>(texel)[1]}, WithinAbs(encoded(light), 2e-3));
            CHECK_THAT(double{std::get<2>(texel)[1]}, WithinAbs(encoded(laid(light)), 2e-3));
            CHECK_THAT(double{std::get<3>(texel)[1]}, WithinAbs(encoded(0.5 * (double{foggy[1]} + laid(double{dusky[1]}))), 2e-3));
        });
    }
}

}
