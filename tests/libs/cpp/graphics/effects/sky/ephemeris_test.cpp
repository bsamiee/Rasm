#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <cmath>
#include <numbers>

#include "data/parameters/vectors.h"
#include "graphics/effects/sky/ephemeris.h"

namespace effects {

namespace {

using Catch::Matchers::WithinAbs;

// --- [VALUES] --------------------------------------------------------------------------

constexpr double degree = std::numbers::pi / 180;

// --- [TYPES] ---------------------------------------------------------------------------

struct Seen {
    double altitude;
    double azimuth;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto seen(const packed_float3& direction, double north = 0) -> Seen {
    return {.altitude = std::asin(double{direction.y}) / degree, .azimuth = std::fmod((std::atan2(double{direction.x}, -double{direction.z}) / degree) - north + 360, 360)};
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

TEST_CASE("The moon, its phase and Sirius stand over Tehran as Astropy finds them, in a scene turned from north", "[sky]") {
    constexpr auto north = -35.0;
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
    const auto moon = seen(sky.moon.direction, north);
    CHECK_THAT(moon.altitude, WithinAbs(69.2204, 0.02));
    CHECK_THAT(moon.azimuth, WithinAbs(113.1486, 0.02 / std::cos(69.2204 * degree)));
    CHECK_THAT(double{sky.phase} / degree, WithinAbs(11.702, 0.02));

    const packed_float3 sirius{.x = -0.187455F, .y = 0.939218F, .z = -0.28763F};
    const auto along = [&](float packed_float3::* axis) { return sky.stars.c0.*axis * sirius.x + sky.stars.c1.*axis * sirius.y + sky.stars.c2.*axis * sirius.z; };
    const auto star = seen({.x = along(&packed_float3::x), .y = along(&packed_float3::y), .z = along(&packed_float3::z)}, north);
    CHECK_THAT(star.altitude, WithinAbs(35.1911, 0.02));
    CHECK_THAT(star.azimuth, WithinAbs(160.1480, 0.02));
}

}
