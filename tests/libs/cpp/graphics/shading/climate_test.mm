#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <functional>
#include <numbers>
#include <ranges>

extern "C" {
#include "graphics/shading/climate.h"
#include "graphics/shading/presets.h"
}

namespace {

using Catch::Matchers::WithinAbs;
using Catch::Matchers::WithinRel;

// --- [VALUES] --------------------------------------------------------------------------

constexpr packed_float3 north{.x = 1, .y = 0, .z = 0};
constexpr packed_float3 east{.x = 0, .y = 0, .z = 1};
constexpr packed_float3 south{.x = -1, .y = 0, .z = 0};
constexpr packed_float3 west{.x = 0, .y = 0, .z = -1};
constexpr packed_float3 level{.x = 0, .y = 1, .z = 0};
constexpr std::array walls{north, east, south, west};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto slant_of(const shading_climate& place) -> double { return 2.0 / 9.0 * double{place.rain_wind} * std::pow(double{place.rain_rate}, -1.0 / 9.0); }

auto mean_over_walls(auto value) -> double {
    return std::ranges::fold_left(walls | std::views::transform([&](const packed_float3& wall) { return double{value(wall)}; }), 0.0, std::plus{}) / double{walls.size()};
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A wet face dries as fast as published for a wall in England, in Rome and in a closed cellar", "[shading][climate]") {
    const auto dried = [](const shading_climate& place) static {
        const auto year = shading_climate_year_of(&place);
        return mean_over_walls([&](const packed_float3& wall) { return shading_climate_drying_on(year, wall); });
    };
    CHECK_THAT(dried(shading_climate_london), WithinRel(0.53, 0.35));
    CHECK_THAT(dried(shading_climate_rome), WithinRel(0.85, 0.15));
    CHECK_THAT(dried(shading_climate_cellar), WithinAbs(0.05, 0.04));
}

TEST_CASE("A year holds as many days that freeze and thaw as stations count", "[shading][climate]") {
    CHECK_THAT(double{shading_climate_year_of(&shading_climate_london).frosts}, WithinRel(27.0, 0.1));
    CHECK_THAT(double{shading_climate_year_of(&shading_climate_rome).frosts}, WithinRel(12.4, 0.1));
    CHECK_THAT(double{shading_climate_year_of(&shading_climate_isfahan).frosts}, WithinRel(66.4, 0.1));
    CHECK(shading_climate_year_of(&shading_climate_cellar).frosts < 0.01F);
}

TEST_CASE("The air alone keeps a face wet for as many hours as airports report over 80% humidity and no frost, 2011 to 2020", "[shading][climate]") {
    const auto hours = [](const shading_climate& place) static { return 8766.0 * double{shading_climate_year_of(&place).wet}; };
    CHECK_THAT(hours(shading_climate_london), WithinRel(4427.0, 0.12));
    CHECK_THAT(hours(shading_climate_rome), WithinRel(3354.0, 0.12));
    CHECK_THAT(hours(shading_climate_isfahan), WithinRel(431.0, 0.12));
    CHECK(hours(shading_climate_cellar) > 7000.0);
    CHECK(hours(shading_climate_museum_room) < 1.0);
}

TEST_CASE("The sun favors the south in the north and the north in the south, and never the east over the west", "[shading][climate]") {
    const auto across = GENERATE(false, true);
    auto place = shading_climate_rome;
    place.latitude = across ? -place.latitude : place.latitude;
    const auto light = shading_climate_year_of(&place).light;
    const auto on = [&](const packed_float3& face) { return double{shading_climate_light_on(light, face)}; };
    CAPTURE(across);
    CHECK(on(across ? north : south) > 2.0 * on(across ? south : north));
    CHECK_THAT(on(east), WithinRel(on(west), 1e-5));
}

TEST_CASE("Walls that look eight ways share the driven rain as the hourly reports of Heathrow and Ciampino do, 2011 to 2020", "[shading][climate]") {
    struct Reported {
        shading_climate place;
        std::array<double, 8> shares;
    };

    const auto [place, shares] =
        GENERATE(Reported{shading_climate_london, {0.117, 0.138, 0.18, 0.341, 0.567, 0.614, 0.404, 0.181}}, Reported{shading_climate_rome, {0.155, 0.204, 0.398, 0.628, 0.61, 0.328, 0.117, 0.107}});
    const auto driven = slant_of(place) * double{place.rain};
    std::ranges::for_each(std::views::enumerate(shares), [&](const auto& reported) {
        const auto& [index, share] = reported;
        const auto bearing = 0.25F * std::numbers::pi_v<float> * static_cast<float>(index);
        CAPTURE(place.rain_bearing, index);
        CHECK_THAT(double{shading_climate_rain_on(place, {.x = std::cos(bearing), .y = 0, .z = std::sin(bearing)}, 10).depth} / driven, WithinAbs(share, 0.08));
    });
}

TEST_CASE("A face meets the rain and its way that a sum over every wind gives", "[shading][climate]") {
    struct Met {
        double depth{};
        double north{};
        double up{};
        double east{};
    };

    constexpr auto winds = 7200UZ;
    const auto face =
        GENERATE(packed_float3{.x = 0.7071F, .y = 0, .z = 0.7071F}, packed_float3{.x = 0.4322F, .y = 0.6F, .z = 0.6732F}, packed_float3{.x = 0.5133F, .y = -0.3122F, .z = 0.7994F}, level);
    const auto slant = slant_of(shading_climate_rome);
    const auto sum = std::ranges::fold_left(std::views::indices(winds), Met{}, [&](const Met& held, std::size_t wind) {
        const auto from = 2.0 * std::numbers::pi * (static_cast<double>(wind) + 0.5) / winds;
        const auto often = (1.0 + 2.0 * double{shading_climate_rome.rain_constancy} * std::cos(from - double{shading_climate_rome.rain_bearing})) / winds;
        const auto struck = often * std::max(double{face.y} + slant * (std::cos(from) * double{face.x} + std::sin(from) * double{face.z}), 0.0);
        return Met{held.depth + struck, held.north - slant * std::cos(from) * struck, held.up - struck, held.east - slant * std::sin(from) * struck};
    });
    const auto closer = -(sum.north * double{face.x} + sum.up * double{face.y} + sum.east * double{face.z});
    const auto rain = shading_climate_rain_on(shading_climate_rome, face, 10);
    CAPTURE(face.x, face.y, face.z);
    CHECK_THAT(double{rain.depth}, WithinRel(sum.depth * double{shading_climate_rome.rain}, 1e-3));
    CHECK_THAT(double{rain.way.x}, WithinAbs(sum.north / closer, 5e-3));
    CHECK_THAT(double{rain.way.y}, WithinRel(sum.up / closer, 5e-3));
    CHECK_THAT(double{rain.way.z}, WithinAbs(sum.east / closer, 5e-3));
}

TEST_CASE("A storm of the year leans as far as the standard drives rain onto a wall", "[shading][climate]") {
    const auto storm = shading_climate_storm_of(shading_climate_rome, shading_climate_year_of(&shading_climate_rome), 0, 3U);
    const auto approach = shading_weather_slant(storm.wind, storm.fall, 10);
    CHECK_THAT(std::hypot(double{approach.slant.x}, double{approach.slant.y}), WithinRel(slant_of(shading_climate_rome), 0.25));
    CHECK(approach.slant.x > 0.0F);
}

TEST_CASE("Air at 20 degrees is saturated at 2339 Pa, and at 60% humidity its dew falls at 12 degrees", "[shading][climate]") {
    CHECK_THAT(double{shading_climate_vapor_pressure(293.15F)}, WithinRel(2339.0, 4e-3));
    CHECK_THAT(double{shading_climate_dew_point(293.15F, 0.6F)}, WithinAbs(285.15, 0.1));
}
