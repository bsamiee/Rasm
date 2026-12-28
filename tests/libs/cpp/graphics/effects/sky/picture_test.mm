#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <flat_map>
#include <limits>
#include <numbers>
#include <ranges>
#include <utility>
#include <vector>

#include "graphics/effects/sky/air.h"
#include "graphics/effects/sky/clouds.h"
#include "graphics/effects/sky/fog.h"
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
    scene.view.camera = {
        .view_to_world = {.rows = {{1, 0, 0, 0}, {0, 1, 0, 0}, {0, 0, 1, 0}, {0, 2, 0, 1}}},
        .lens = {.kind = shading_camera_projection_equirectangular, .width = across, .height = down, .size = {2 * std::numbers::pi_v<float>, std::numbers::pi_v<float>}}
    };
    scene.view.depth = {.scale = 1, .offset = 0, .empty = std::numeric_limits<float>::infinity(), .reciprocal = 0};
    return scene;
}

auto luminance(const auto& color) -> double { return (0.2126 * double{color[0]}) + (0.7152 * double{color[1]}) + (0.0722 * double{color[2]}); }

auto overcast() -> effect_cloud_deck {
    return {
        .body = effect_cloud_body_sheet,
        .base_height = 1000,
        .depth = 1000,
        .coverage = 1,
        .sheet = {.cell = 2000, .roll = 1},
        .edge = {.turbulence = 200, .interface = 10, .stretch = 1},
        .matter = {.diameter = 14.0e-6F, .crystal = 60.0e-6F}
    };
}

auto under(const effect_cloud_deck& deck) -> effect_cloud_drawing { return {.decks = &deck, .count = 1, .reach = 1.0e5F, .samples = 8, .shadow_steps = 1, .near_steps = 1, .cells = 8, .share = 1}; }

auto with_plan(const effect_sky_scene& scene, std::uint64_t held, std::invocable<const scheduling_plan&> auto read) {
    const scheduling_request request{.width = width, .height = height, .held = held};
    const auto size = effect_sky_plan(&scene, &request, nullptr, 0U, nullptr);
    REQUIRE(size > 0U);
    std::vector<std::max_align_t> storage((size + sizeof(std::max_align_t) - 1U) / sizeof(std::max_align_t));
    REQUIRE(effect_sky_plan(&scene, &request, storage.data(), size, nullptr) == size);
    return read(*static_cast<const scheduling_plan*>(__builtin_assume_aligned(storage.data(), alignof(scheduling_plan))));
}

auto tables(const effect_sky_scene& scene) -> std::flat_map<std::uint32_t, std::uint64_t> {
    return with_plan(scene, 0U, [](const scheduling_plan& plan) static {
        return graphics::scheduling::listed(plan.resources, plan.resource_count)
               | std::views::filter([](const scheduling_resource& kept) static { return kept.source == scheduling_source_prepared; })
               | std::views::transform([](const scheduling_resource& kept) static { return std::pair{kept.role, kept.identity}; })
               | std::ranges::to<std::flat_map<std::uint32_t, std::uint64_t>>();
    });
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

TEST_CASE("A body in an environment sends its whole light, whatever angle it covers and from whatever side it is lit", "[gpu][sky]") {
    @autoreleasepool {
        constexpr std::uint32_t across = 256U;
        constexpr std::uint32_t down = 128U;
        const auto angle = GENERATE(0.00465F, 0.3F, 0.7F);
        const auto returning = GENERATE(false, true);
        CAPTURE(angle, returning);
        auto scene = clear_day(across, down);
        scene.air.count = 0;
        scene.air.ground = {};
        scene.bodies[0].angular_radius = angle;
        scene.bodies[0].direction = toward(50);
        const auto body = scene.bodies[0].direction;
        const auto lit = effect_sky_body{.direction = body, .angular_radius = angle, .light = {.x = 1, .y = 1, .z = 1}, .lit = {.x = 1, .y = 0, .z = 0}, .north = {.x = 0, .y = 1, .z = 0}};
        scene.bodies[0] = returning ? lit : scene.bodies[0];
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
        CHECK_THAT(arriving, WithinRel(133.0e3, 0.02));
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
        std::ranges::for_each(std::views::zip(linear, encoded[0], encoded[1]), [](const auto& texel) static {
            const auto& [before, alone, behind] = texel;
            const auto light = double{before[1]};
            const auto expected = light > 0.0031308 ? (1.055 * std::pow(light, 1 / 2.4)) - 0.055 : 12.92 * light;
            CAPTURE(light);
            CHECK_THAT(double{alone[1]}, WithinAbs(expected, 2e-3));
            CHECK_THAT(double{behind[1]}, WithinAbs(expected, 2e-3));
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
        scene.view = shading_camera_part(scene.view, {static_cast<float>(half * height), 0, height, height}, height, height);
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
            .lens = {.kind = shading_camera_projection_rectilinear, .width = width, .height = height, .size = {0.02F, 0.01F}}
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

TEST_CASE("Sun and sky share the light on level ground as on photographed clear days", "[gpu][sky]") {
    @autoreleasepool {
        constexpr std::uint32_t across = 256U;
        constexpr std::uint32_t down = 128U;

        struct Day {
            double elevation;
            double share;
        };

        const auto day = GENERATE(Day{8, 0.7}, Day{26, 3.2}, Day{45, 4.9}, Day{64, 5.9});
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
        std::array<metal_light, effect_sky_most_bodies> lamps{};
        REQUIRE(effect_sky_lights_read(&scene, lamps.data()) == 1U);
        const auto spread = std::numbers::pi * std::pow(std::sin(double{lamps[0].angular_radius}), 2.0);
        const auto sun = spread * luminance(std::array{lamps[0].radiance.x, lamps[0].radiance.y, lamps[0].radiance.z}) * double{scene.bodies[0].direction.y};
        CHECK_THAT(sun / sky, WithinRel(day.share, 0.15));
    }
}

TEST_CASE("Every layer a caller gives is read, and one last pass alone encodes", "[sky]") {
    const auto given = GENERATE(0ULL, 1ULL << effect_sky_role_scene, 1ULL << effect_sky_role_sky, (1ULL << effect_sky_role_scene) | (1ULL << effect_sky_role_sky));
    const auto depth = GENERATE(0ULL, 1ULL << effect_sky_role_depth);
    const auto airless = GENERATE(false, true);
    const auto cloudy = GENERATE(false, true);
    const auto fogs = GENERATE(0U, 1U, 2U);
    CAPTURE(given, depth, airless, cloudy, fogs);
    const auto deck = overcast();
    const auto drawing = under(deck);
    const std::array painted{effect_sky_fog{.extinction = 0.01F, .thickness = 10, .samples = 1, .colors = 1}, effect_sky_fog{.extinction = 0.01F, .thickness = 10, .samples = 1, .colors = 1}};
    auto scene = clear_day(width, height);
    scene.encoding.transfer = shading_color_transfer_srgb;
    scene.air.count = airless ? 0U : scene.air.count;
    scene.count = airless ? 0U : 1U;
    scene.clouds = cloudy ? &drawing : nullptr;
    scene.fogs = painted.data();
    scene.fog_count = fogs;
    with_plan(scene, given | depth, [&](const scheduling_plan& plan) {
        const auto resources = graphics::scheduling::listed(plan.resources, plan.resource_count);
        const auto passes = graphics::scheduling::listed(plan.passes, plan.pass_count);
        const auto arguments = [](const scheduling_pass& pass) static { return graphics::scheduling::listed(pass.arguments, pass.argument_count); };
        const auto touches = [&](const scheduling_pass& pass, std::uint32_t role, scheduling_access access) {
            return std::ranges::any_of(arguments(pass), [&](const scheduling_argument& argument) {
                return argument.resource != 0U && argument.access == access && resources[argument.resource - 1U].source == scheduling_source_caller && resources[argument.resource - 1U].role == role;
            });
        };
        const auto encodes = [&](const scheduling_pass& pass) {
            return std::ranges::any_of(arguments(pass), [](const scheduling_argument& argument) static {
                const auto is_lens = argument.kind == scheduling_argument_kind_record && argument.size == sizeof(effect_sky_lens);
                return is_lens && static_cast<const effect_sky_lens*>(argument.bytes)->encoding.transfer == shading_color_transfer_srgb;
            });
        };
        const auto is_read = [&](std::uint32_t role) { return std::ranges::any_of(passes, [&](const scheduling_pass& pass) { return touches(pass, role, scheduling_access_read); }); };
        CHECK(is_read(effect_sky_role_scene) == ((given & (1ULL << effect_sky_role_scene)) != 0U));
        CHECK(is_read(effect_sky_role_sky) == ((given & (1ULL << effect_sky_role_sky)) != 0U));
        CHECK(std::ranges::count_if(passes, encodes) == 1);
        CHECK(encodes(passes.back()));
        CHECK(touches(passes.back(), effect_sky_role_picture, scheduling_access_written));
    });
}

TEST_CASE("A scene without depth stands before the clouds", "[gpu][sky]") {
    @autoreleasepool {
        const auto deck = overcast();
        const auto drawing = under(deck);
        auto scene = clear_day(width, height);
        scene.clouds = &drawing;
        const test::metal::Operation_stage stage{width, height};
        const auto painted = [&](float level) { return stage.plane([level](std::uint32_t, std::uint32_t) -> std::array<float, 4> { return {level, level, level, 1}; }); };
        const auto drawn =
            stage.picture(effect_sky_plan, scene, effect_sky_role_picture, {{.role = effect_sky_role_scene, .object = painted(0.25F)}, {.role = effect_sky_role_clouds, .object = painted(0.75F)}});
        CHECK_THAT(drawn.front()[1], WithinAbs(0.25, 1.0e-4));
        CHECK_THAT(drawn.back()[1], WithinAbs(0.25, 1.0e-4));
    }
}

}
