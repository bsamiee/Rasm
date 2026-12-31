#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <iterator>
#include <limits>
#include <numbers>
#include <ranges>
#include <vector>

#include "graphics/imaging/analysis/lighting.h"
#include "graphics/imaging/analysis/measurement.h"
#include "graphics/imaging/relighting.h"
#include "graphics/shading/light/rigs.h"
#include "metal/buffer.hxx"
#include "metal/operation.hxx"
#include "metal/refusals.hxx"

namespace imaging {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr imaging_lighting settings{
    .light = {.rgb = {.x = 0.2126F, .y = 0.7152F, .z = 0.0722F}},
    .to_xyz = {.c0 = {.x = 0.4124F, .y = 0.2126F, .z = 0.0193F}, .c1 = {.x = 0.3576F, .y = 0.7152F, .z = 0.1192F}, .c2 = {.x = 0.1805F, .y = 0.0722F, .z = 0.9505F}},
    .likeness = 0.06F,
    .height = 0.7F
};

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("An even gray at the white of D65 has the temperature and tint the CIE gives it", "[gpu][analysis]") {
    test::metal::with_stage(48U, 32U, [](const test::metal::Operation_stage& stage) static {
        constexpr auto gray = 0.3F;
        const auto readings = stage.picture(imaging_lighting_plan,
            settings,
            imaging_light_role_readings,
            {{.role = imaging_light_role_scene, .object = stage.solid(std::array{gray, gray, gray, 1.0F})}},
            test::metal::Extent{.width = imaging_measured_columns, .height = imaging_light_row_count});
        imaging_light light{};
        imaging_light_read(&settings, readings.front().data(), nullptr, &light);
        CHECK(light.found == 1U);
        CHECK_THAT(light.temperature, Catch::Matchers::WithinAbs(6504.0, 60.0));
        CHECK_THAT(light.tint, Catch::Matchers::WithinAbs(0.0032, 0.0005));
    });
}

TEST_CASE("A rig turned to the light of a photograph writes the lamps it has room for and turns every card", "[native][analysis]") {
    const auto room = GENERATE(0U, 1U, 4U);
    CAPTURE(room);
    constexpr auto turn = std::numbers::pi_v<float> / 4.0F;
    constexpr std::array lamps{
        shading_light_rig_lamp{.role = shading_light_rig_role_key}, shading_light_rig_lamp{.role = shading_light_rig_role_fill}, shading_light_rig_lamp{.role = shading_light_rig_role_top}
    };
    constexpr std::array cards{shading_light_rig_card{.azimuth = 0.25F}, shading_light_rig_card{.azimuth = -0.5F}};
    const shading_light_rig rig{.lamps = {.first = lamps.data(), .count = lamps.size()}, .cards = {.first = cards.data(), .count = cards.size()}};
    const shading_light_daylight dark{};
    const imaging_light light{
        .direction = {.x = std::sin(turn), .y = 0.0F, .z = std::cos(turn)}, .key = {.x = 1.0F, .y = 1.0F, .z = 1.0F}, .fill = {.x = 1.0F, .y = 1.0F, .z = 1.0F}, .steepest = 1.0F
    };
    std::array<shading_light_rig_lamp, 4> written{};
    std::array<shading_light_rig_card, cards.size()> turned{};
    const auto followed = imaging_rig_follow(&rig, &dark, &light, nullptr, 0U, room, room == 0U ? nullptr : written.data(), turned.data());
    CHECK(followed.lamps.count == std::min<std::size_t>(room, lamps.size()));
    CHECK(followed.cards.count == cards.size());
    CHECK_THAT(turned[0].azimuth, Catch::Matchers::WithinAbs(double{cards[0].azimuth + turn}, 1e-6));
    CHECK_THAT(turned[1].azimuth, Catch::Matchers::WithinAbs(double{cards[1].azimuth + turn}, 1e-6));
}

TEST_CASE("The sun counts among the lamps a picture of a rig can hold, and a lamp turned off does not", "[native][analysis]") {
    std::vector<shading_light_rig_lamp> lamps(imaging_rig_most_glows);
    shading_light_daylight day{};
    std::ranges::copy(std::views::indices(std::size(day.elevations)), std::begin(day.elevations));
    std::ranges::copy(std::views::indices(std::size(day.depths)), std::begin(day.depths));
    std::ranges::fill(day.sun, packed_float3{.x = 1.0F, .y = 1.0F, .z = 1.0F});
    const shading_light_rig rig{.illuminance = 1.0F, .distance = 3.0F, .sky = {.kind = shading_light_sky_kind_clear, .sun = 1.0F}, .lamps = {.first = lamps.data(), .count = imaging_rig_most_glows}};
    const imaging_rig_picture picture{.rig = &rig, .daylight = &day};
    test::metal::refuses(imaging_rig_picture_plan, picture, "rig.lamps");
    lamps.back().stops = -std::numeric_limits<float>::infinity();
    constexpr scheduling_request request{.width = 32U, .height = 32U};
    CHECK(imaging_rig_picture_plan(&picture, &request, nullptr, 0U, nullptr) > 0U);
}

}
