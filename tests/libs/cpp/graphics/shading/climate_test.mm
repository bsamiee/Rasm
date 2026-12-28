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
}

namespace {

using Catch::Matchers::WithinAbs;
using Catch::Matchers::WithinRel;

// --- [VALUES] --------------------------------------------------------------------------

constexpr shading_climate london{
    .latitude = 0.8985F,
    .elevation = 25,
    .temperature = 284.85F,
    .temperature_season = 6.8F,
    .temperature_day = 3.9F,
    .temperature_spread = 3.8F,
    .humidity = 0.73F,
    .humidity_season = -0.07F,
    .rain = 0.615F,
    .rain_season = -0.06F,
    .rain_days = 112,
    .rain_rate = 1.5F,
    .rain_wind = 3.8F,
    .rain_bearing = 4.0143F,
    .rain_constancy = 0.35F,
    .sunshine = 1675,
    .sunshine_season = 0.57F,
    .daylight = 1,
    .wind = 3.8F,
    .roughness = 0.03F
};
constexpr shading_climate rome{
    .latitude = 0.7295F,
    .elevation = 129,
    .temperature = 288.95F,
    .temperature_season = 8.9F,
    .temperature_day = 5.6F,
    .temperature_spread = 2.8F,
    .humidity = 0.71F,
    .humidity_season = -0.06F,
    .rain = 0.752F,
    .rain_season = -0.41F,
    .rain_days = 74,
    .rain_rate = 1.5F,
    .rain_wind = 3,
    .rain_bearing = 3.1416F,
    .rain_constancy = 0.3F,
    .sunshine = 2724,
    .sunshine_season = 0.38F,
    .daylight = 1,
    .wind = 3,
    .roughness = 0.03F
};
constexpr shading_climate isfahan{
    .latitude = 0.5693F,
    .elevation = 1550,
    .temperature = 290.15F,
    .temperature_season = 12.8F,
    .temperature_day = 7.4F,
    .temperature_spread = 4.8F,
    .humidity = 0.35F,
    .humidity_season = -0.18F,
    .rain = 0.136F,
    .rain_season = -0.96F,
    .rain_days = 22,
    .rain_rate = 1.5F,
    .rain_wind = 1.7F,
    .sunshine = 3368,
    .sunshine_season = 0.28F,
    .daylight = 1,
    .wind = 1.7F,
    .roughness = 0.03F
};
constexpr shading_climate cellar{
    .latitude = 0.8727F,
    .temperature = 285.15F,
    .temperature_season = 2,
    .temperature_day = 0.2F,
    .temperature_spread = 0.5F,
    .humidity = 0.85F,
    .humidity_season = 0.05F,
    .rain_rate = 1,
    .wind = 0.05F,
    .roughness = 0.001F
};

constexpr packed_float3 north{.x = 1, .y = 0, .z = 0};
constexpr packed_float3 east{.x = 0, .y = 0, .z = 1};
constexpr packed_float3 south{.x = -1, .y = 0, .z = 0};
constexpr packed_float3 west{.x = 0, .y = 0, .z = -1};
constexpr packed_float3 level{.x = 0, .y = 1, .z = 0};
constexpr std::array walls{north, east, south, west};

// --- [OPERATIONS] ----------------------------------------------------------------------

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
    CHECK_THAT(dried(london), WithinRel(0.53, 0.35));
    CHECK_THAT(dried(rome), WithinRel(0.85, 0.15));
    CHECK_THAT(dried(cellar), WithinAbs(0.05, 0.04));
}

TEST_CASE("A year holds as many days that freeze and thaw as stations count", "[shading][climate]") {
    CHECK_THAT(double{shading_climate_year_of(&london).frosts}, WithinRel(27.0, 0.1));
    CHECK_THAT(double{shading_climate_year_of(&rome).frosts}, WithinRel(12.4, 0.1));
    CHECK_THAT(double{shading_climate_year_of(&isfahan).frosts}, WithinRel(66.4, 0.1));
    CHECK(shading_climate_year_of(&cellar).frosts < 0.01F);
}

TEST_CASE("The sun favors the south in the north and the north in the south, and never the east over the west", "[shading][climate]") {
    const auto across = GENERATE(false, true);
    auto place = rome;
    place.latitude = across ? -place.latitude : place.latitude;
    const auto light = shading_climate_year_of(&place).light;
    const auto on = [&](const packed_float3& face) { return double{shading_climate_light_on(light, face)}; };
    CAPTURE(across);
    CHECK(on(across ? north : south) > 2.0 * on(across ? south : north));
    CHECK_THAT(on(east), WithinRel(on(west), 1e-5));
    CHECK_THAT(on(level), WithinRel(double{light.toward.y} + double{light.sky}, 0.03));
}

TEST_CASE("A room gets its share of the light and no rain", "[shading][climate]") {
    auto gallery = rome;
    gallery.daylight = 0.0017F;
    const auto open = shading_climate_light_on(shading_climate_year_of(&rome).light, south);
    CHECK_THAT(double{shading_climate_light_on(shading_climate_year_of(&gallery).light, south)}, WithinRel(0.0017 * double{open}, 1e-3));
    CHECK(shading_climate_rain_on(cellar, south, 2) == 0.0F);
    CHECK(shading_climate_light_on(shading_climate_year_of(&cellar).light, south) == 0.0F);
}

TEST_CASE("Rain on walls adds up to the driving rain of the standard, most on the wall that meets the wind", "[shading][climate]") {
    const auto place = GENERATE(london, rome);
    const auto on = [&](const packed_float3& face) { return double{shading_climate_rain_on(place, face, 10)}; };
    const auto driven = 2.0 / 9.0 * double{place.rain_wind} * std::pow(double{place.rain_rate}, -1.0 / 9.0) * double{place.rain};
    const packed_float3 meeting{.x = std::cos(place.rain_bearing), .y = 0, .z = std::sin(place.rain_bearing)};
    const packed_float3 sheltered{.x = -meeting.x, .y = 0, .z = -meeting.z};
    CHECK_THAT(mean_over_walls(on), WithinRel(driven / std::numbers::pi, 1e-3));
    CHECK_THAT(on(meeting) - on(sheltered), WithinRel(double{place.rain_constancy} * driven, 1e-3));
    CHECK_THAT(on(level), WithinRel(double{place.rain}, 1e-3));
}

TEST_CASE("The storms of a year bring its rain, and lean as it is driven", "[shading][climate]") {
    const auto year = shading_climate_year_of(&rome);
    const auto storm = shading_climate_storm_of(rome, year, 0, 3U);
    const auto approach = shading_weather_slant(storm.wind, storm.fall, 10);
    CHECK_THAT(double{storm.fall.rate} * double{storm.seconds} / 3.6e6 * double{rome.rain_days}, WithinRel(double{rome.rain}, 1e-4));
    CHECK_THAT(std::hypot(double{approach.slant.x}, double{approach.slant.y}), WithinRel(2.0 / 9.0 * double{rome.rain_wind} * std::pow(double{rome.rain_rate}, -1.0 / 9.0), 0.25));
    CHECK(approach.slant.x > 0.0F);
    CHECK(shading_climate_storm_of(isfahan, shading_climate_year_of(&isfahan), -1, 3U).fall.frozen > storm.fall.frozen);
    CHECK(shading_climate_storm_of(rome, year, 1, 3U).fall.frozen < 0.01F);
}

TEST_CASE("Air at its dew point is saturated", "[shading][climate]") {
    const auto humidity = GENERATE(0.2F, 0.6F, 1.0F);
    const auto temperature = GENERATE(263.0F, 293.0F, 313.0F);
    const auto dew = shading_climate_dew_point(temperature, humidity);
    CHECK_THAT(double{shading_climate_vapor_pressure(dew)}, WithinRel(double{humidity} * double{shading_climate_vapor_pressure(temperature)}, 1e-3));
}
