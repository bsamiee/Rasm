#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <cmath>
#include <numbers>

#include "graphics/effects/sky/ephemeris.h"
#include "graphics/shading/primitives.h"

namespace effects {

using Catch::Matchers::WithinAbs;

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr double degree = std::numbers::pi / 180;

struct Seen {
    double altitude;
    double azimuth;
};

auto seen(const packed_float3& direction) -> Seen {
    const auto turned = std::atan2(double{direction.x}, -double{direction.z}) / degree;
    return {.altitude = std::asin(double{direction.y}) / degree, .azimuth = turned < 0 ? turned + 360 : turned};
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("The sun stands where NREL's worked example puts it, refraction included", "[sky]") {
    const effect_sky_place golden{
        .time = 1066419030,
        .latitude = static_cast<float>(39.742476 * degree),
        .longitude = static_cast<float>(-105.1786 * degree),
        .elevation = 1830.14F,
        .pressure = 82000,
        .temperature = 284.15F,
        .delay = 67
    };
    const auto sun = seen(effect_sky_bodies_read(&golden).sun.direction);
    CHECK_THAT(90 - sun.altitude, WithinAbs(50.11162, 0.01));
    CHECK_THAT(sun.azimuth, WithinAbs(194.34024, 0.01));
}

TEST_CASE("Moon and stars stand over a place where another library finds them, whichever way north lies", "[sky]") {
    const auto north = GENERATE(0.0, 90.0, -35.0);
    CAPTURE(north);
    const effect_sky_place tehran{
        .time = 1798142400,
        .latitude = static_cast<float>(35.6892 * degree),
        .longitude = static_cast<float>(51.3890 * degree),
        .elevation = 1200,
        .north = static_cast<float>(north * degree),
        .temperature = 283,
        .delay = 75.66F
    };
    const auto sky = effect_sky_bodies_read(&tehran);
    const auto level = [&](double azimuth) { return std::fmod(azimuth - north + 360, 360); };
    const auto moon = seen(sky.moon.direction);
    CHECK_THAT(moon.altitude, WithinAbs(69.2179, 0.02));
    CHECK_THAT(level(moon.azimuth), WithinAbs(113.1477, 0.02 / std::cos(69.2179 * degree)));
    CHECK_THAT(double{sky.phase} / degree, WithinAbs(11.431, 1.0));

    const packed_float3 fixed{.x = -0.187455F, .y = 0.939218F, .z = -0.28763F};
    const auto along = [&](float packed_float3::* axis) { return sky.stars.c0.*axis * fixed.x + sky.stars.c1.*axis * fixed.y + sky.stars.c2.*axis * fixed.z; };
    const auto star = seen({.x = along(&packed_float3::x), .y = along(&packed_float3::y), .z = along(&packed_float3::z)});
    CHECK_THAT(star.altitude, WithinAbs(35.1926, 0.02));
    CHECK_THAT(level(star.azimuth), WithinAbs(160.1548, 0.02));
}

}
