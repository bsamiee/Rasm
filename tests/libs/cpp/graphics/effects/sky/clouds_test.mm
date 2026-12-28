#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <array>
#include <cmath>
#include <span>

#include "graphics/effects/sky/clouds.h"
#include "graphics/effects/sky/soundings.h"
#include "graphics/shading/weather.h"

namespace effects {

using Catch::Matchers::WithinAbs;
using Catch::Matchers::WithinRel;

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A deck stands where Bolton's formula saturates rising air, as high as that stays warmer than the air around it", "[clouds]") {
    constexpr effect_cloud_deck stated{.body = effect_cloud_body_updrafts, .base_height = 700, .depth = 500};
    const auto formed = [&](std::span<const shading_weather_level> air) {
        return effect_cloud_formed(&stated, air.data(), air.size(), static_cast<effect_cloud_derived_flags>(effect_cloud_derived_flags_base | effect_cloud_derived_flags_depth));
    };
    constexpr std::array stormy{
        shading_weather_level{.height = 0, .temperature = 303.15F, .dew_point = 293.15F, .wind = {.x = 2, .y = 0, .z = 0}},
        shading_weather_level{.height = 11000, .temperature = 216.65F, .dew_point = 200.0F, .wind = {.x = 32, .y = 0, .z = 0}},
        shading_weather_level{.height = 20000, .temperature = 216.65F, .dew_point = 190.0F, .wind = {.x = 32, .y = 0, .z = 0}}
    };
    constexpr std::array capped{
        shading_weather_level{.height = 0, .temperature = 295.15F, .dew_point = 287.15F, .wind = {}},
        shading_weather_level{.height = 2000, .temperature = 277.5F, .dew_point = 275.0F, .wind = {}},
        shading_weather_level{.height = 2300, .temperature = 281, .dew_point = 260, .wind = {}},
        shading_weather_level{.height = 11000, .temperature = 220, .dew_point = 200, .wind = {}}
    };
    const double saturated = 56 + (1 / ((1 / (293.15 - 56)) + (std::log(303.15 / 293.15) / 800)));
    const auto storm = formed(stormy);
    CHECK_THAT(double{storm.base_height}, WithinRel((303.15 - saturated) * 1004.0 / 9.80665, 0.05));
    CHECK_THAT(storm.base_height + storm.depth, WithinAbs(12000, 1500));
    CHECK(storm.lean.x == stated.lean.x);
    const auto fair = formed(capped);
    CHECK(fair.base_height + fair.depth <= 2400);
}

}
