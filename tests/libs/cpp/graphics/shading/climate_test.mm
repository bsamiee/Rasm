#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <numbers>
#include <ranges>

extern "C" {
#include "graphics/shading/climate.h"
#include "graphics/shading/presets.h"
}

namespace {

using Catch::Matchers::WithinAbs;
using Catch::Matchers::WithinRel;

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("The air alone keeps a face wet for as many hours as airports report over 80% humidity and no frost, 2011 to 2020", "[shading][climate]") {
    const auto hours = [](const shading_climate& place) static { return 8766.0 * double{shading_climate_year_of(&place).wet}; };
    CHECK_THAT(hours(shading_climate_london), WithinRel(4427.0, 0.12));
    CHECK_THAT(hours(shading_climate_rome), WithinRel(3354.0, 0.12));
    CHECK_THAT(hours(shading_climate_isfahan), WithinRel(431.0, 0.12));
    CHECK(hours(shading_climate_cellar) > 7000.0);
    CHECK(hours(shading_climate_museum_room) < 1.0);
}

TEST_CASE("Walls that look eight ways share the driven rain as the hourly reports of Heathrow and Ciampino do, 2011 to 2020", "[shading][climate]") {
    struct Reported {
        shading_climate place;
        std::array<double, 8> shares;
    };

    const auto [place, shares] =
        GENERATE(Reported{shading_climate_london, {0.117, 0.138, 0.18, 0.341, 0.567, 0.614, 0.404, 0.181}}, Reported{shading_climate_rome, {0.155, 0.204, 0.398, 0.628, 0.61, 0.328, 0.117, 0.107}});
    const auto driven = 2.0 / 9.0 * double{place.rain_wind} * std::pow(double{place.rain_rate}, -1.0 / 9.0) * double{place.rain};
    std::ranges::for_each(std::views::enumerate(shares), [&](const auto& reported) {
        const auto& [index, share] = reported;
        const auto bearing = 0.25F * std::numbers::pi_v<float> * static_cast<float>(index);
        CAPTURE(place.rain_bearing, index);
        CHECK_THAT(double{shading_climate_rain_on(place, {.x = std::cos(bearing), .y = 0, .z = std::sin(bearing)}, 10).depth} / driven, WithinAbs(share, 0.08));
    });
}
