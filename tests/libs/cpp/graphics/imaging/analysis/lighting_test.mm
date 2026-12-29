#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <array>
#include <cstdint>

#include "graphics/imaging/analysis/lighting.h"
#include "graphics/imaging/analysis/measurement.h"
#include "metal/operation.hxx"

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr imaging_lighting settings{
    .light = {.rgb = {.x = 0.2126F, .y = 0.7152F, .z = 0.0722F}},
    .to_xyz = {.c0 = {.x = 0.4124F, .y = 0.2126F, .z = 0.0193F}, .c1 = {.x = 0.3576F, .y = 0.7152F, .z = 0.1192F}, .c2 = {.x = 0.1805F, .y = 0.0722F, .z = 0.9505F}},
    .likeness = 0.06F,
    .height = 0.7F
};

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("An even gray at the white of D65 has the temperature and tint the CIE gives it", "[gpu][analysis]") {
    constexpr auto gray = 0.3F;
    @autoreleasepool {
        const test::metal::Operation_stage stage{48U, 32U};
        const auto readings = stage.picture(imaging_lighting_plan,
            settings,
            imaging_light_role_readings,
            {{.role = imaging_light_role_scene, .object = stage.plane([](std::uint32_t, std::uint32_t) static { return std::array{gray, gray, gray, 1.0F}; })}},
            {.width = imaging_measured_columns, .height = imaging_light_row_count});
        imaging_light light{};
        imaging_light_read(&settings, readings.front().data(), nullptr, &light);
        CHECK(light.found == 1U);
        CHECK_THAT(light.temperature, Catch::Matchers::WithinAbs(6504.0, 60.0));
        CHECK_THAT(light.tint, Catch::Matchers::WithinAbs(0.0032, 0.0005));
    }
}

}
