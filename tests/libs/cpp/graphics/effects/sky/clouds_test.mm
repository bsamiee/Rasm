#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <array>
#include <bit>
#include <cmath>
#include <limits>

#include "metal/image.hpp"

extern "C" {
#include "graphics/effects/sky/air.h"
#include "graphics/effects/sky/clouds.h"
#include "graphics/effects/sky/soundings.h"
}

namespace effects {

using Catch::Matchers::WithinAbs;
using Catch::Matchers::WithinRel;

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr metal_varying_parameters whole{.coverage = {}, .value = 1, .least = 1};

auto overcast() -> effect_cloud_deck {
    return {
        .places = {.cover = whole, .growth = whole, .lift = {.coverage = {}, .value = 0, .least = 1}, .water = whole, .refinement = whole, .within = {}, .center = {}, .extent = 1.0e9F},
        .sheet = {.base = 1000, .depth = 1000, .cell = 2000, .cells = effect_cloud_cells_closed, .coverage = 1, .roll = 1, .wavelength = 1000, .pouch = 1000},
        .edge = {.turbulence = 200, .protrusion = 0.2F, .roughness = 1, .interface = 10, .stretch = 1},
        .matter = {.condensate = 1, .water = 1.0e-3F, .diameter = 14.0e-6F, .freezing = 20000, .glaciation = 1000, .crystal = 60.0e-6F},
        .body = effect_cloud_body_sheet,
        .seed = 3
    };
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Painted cloud keeps its stated color from the ground, from within and along its edge", "[gpu][clouds]") {
    constexpr NSUInteger side = 32;
    const auto altitude = GENERATE(0.0F, 950.0F, 1500.0F);
    CAPTURE(altitude);
    imaging::with_image(side, side, [altitude](const imaging::Image& image) {
        constexpr std::array color{0.2F, 0.5F, 0.9F, 1.0F};
        const auto ink = image.solid(color);
        auto deck = overcast();
        deck.paint.look = {.colors = std::bit_cast<metal_table_texture>(ink.gpuResourceID), .extinction = {8, 8, 8}, .absorbed = 1, .lit = 0.5F};
        const effect_cloud_march march{.march = {.samples = 128, .octaves = 3, .growth = 1, .cutoff = 1.0e-4F}, .reach = 1.0e5F, .decks = 1, .shadow_steps = 8, .near_steps = 2, .shadow_growth = 1};
        effect_sky_medium medium{};
        medium.radius = 6.36e6F;
        medium.top = 1.0e5F;
        effect_sky_sight sight{};
        std::ranges::fill(sight.bodies, effect_sky_source{.direction = {0, 1, 0}});
        sight.count = 1;
        effect_cloud_frame frame{};
        frame.view.camera = {
            .view_to_world = {.rows = {{1, 0, 0, 0}, {0, 0, 1, 0}, {0, -1, 0, 0}, {0, altitude, 0, 1}}},
            .lens = {.kind = metal_projection_code_rectilinear, .width = side, .height = side, .size = {0.5F, 0.5F}}
        };
        frame.view.depth = {.scale = 1, .offset = 0, .empty = std::numeric_limits<float>::infinity(), .reciprocal = 0};
        frame.pitch = {1, 1};
        frame.ground = medium.radius;
        const auto drawn = image.pass(
            {.entry = "effect_cloud_layer",
                .buffers =
                    {{.index = 0, .buffer = image.uniform(deck)},
                        {.index = 1, .buffer = image.uniform(march)},
                        {.index = 2, .buffer = image.uniform(medium)},
                        {.index = 3, .buffer = image.uniform(sight)},
                        {.index = 4, .buffer = image.uniform(frame)}},
                .indirect_resources = {ink}});
        image.each_pixel(drawn, [&](NSUInteger x, NSUInteger y, const std::array<float, 4>& texel) {
            CAPTURE(x, y);
            CHECK(texel[3] > 0.99F);
            CHECK_THAT(texel[0], WithinAbs(color[0] * texel[3], 2e-3));
            CHECK_THAT(texel[1], WithinAbs(color[1] * texel[3], 2e-3));
            CHECK_THAT(texel[2], WithinAbs(color[2] * texel[3], 2e-3));
        });
    });
}

TEST_CASE("A deck stands where a sounding lets air rise, and keeps every number the author holds", "[clouds]") {
    constexpr std::array air{
        shading_weather_level{.height = 0, .temperature = 303.15F, .dew_point = 293.15F, .wind = {2, 0, 0}},
        shading_weather_level{.height = 11000, .temperature = 216.65F, .dew_point = 200.0F, .wind = {32, 0, 0}},
        shading_weather_level{.height = 20000, .temperature = 216.65F, .dew_point = 190.0F, .wind = {32, 0, 0}}
    };
    effect_cloud_deck stated = overcast();
    stated.body = effect_cloud_body_updrafts;
    stated.updrafts = {.condensation = 700, .growth = 500, .spacing = 4000, .radius = 900};
    const double saturated = 56 + 1 / (1 / (293.15 - 56) + std::log(303.15 / 293.15) / 800);
    const auto formed = effect_cloud_formed(&stated, air.data(), air.size(), static_cast<effect_cloud_derived_flags>(effect_cloud_derived_flags_base | effect_cloud_derived_flags_top));
    CHECK_THAT(double{formed.updrafts.condensation}, WithinRel((303.15 - saturated) * 1004.0 / 9.80665, 0.05));
    CHECK_THAT(formed.updrafts.condensation + formed.updrafts.growth, WithinAbs(12000, 1500));
    CHECK(formed.lean.x == stated.lean.x);
    constexpr std::array capped{
        shading_weather_level{.height = 0, .temperature = 295.15F, .dew_point = 287.15F, .wind = {}},
        shading_weather_level{.height = 2000, .temperature = 277.5F, .dew_point = 275.0F, .wind = {}},
        shading_weather_level{.height = 2300, .temperature = 281, .dew_point = 260, .wind = {}},
        shading_weather_level{.height = 11000, .temperature = 220, .dew_point = 200, .wind = {}}
    };
    const auto fair = effect_cloud_formed(&stated, capped.data(), capped.size(), static_cast<effect_cloud_derived_flags>(effect_cloud_derived_flags_base | effect_cloud_derived_flags_top));
    CHECK(fair.updrafts.condensation + fair.updrafts.growth <= 2400);
    const auto kept = effect_cloud_formed(&stated, air.data(), air.size(), effect_cloud_derived_flags_none);
    CHECK(kept.updrafts.condensation == 700);
    CHECK(kept.updrafts.growth == 500);
}

}
