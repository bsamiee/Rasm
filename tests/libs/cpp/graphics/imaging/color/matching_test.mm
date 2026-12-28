#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <array>
#include <cstdint>
#include <limits>

#include "metal/operation.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/color/grading.h"
#include "graphics/imaging/color/matching.h"
#include "graphics/shading/color/spaces.h"
}

namespace imaging {
namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::uint32_t side = 8;
constexpr std::array cool{0.12F, 0.2F, 0.45F, 1.0F};
constexpr std::array warm{0.6F, 0.35F, 0.2F, 1.0F};
constexpr imaging_match_fit fit{.rounds = 32, .side = 17, .smoothing = 0, .seed = 3, .adaptation = 1, .span = 1.25F, .clipping = 1, .peak = 1};
constexpr Color_match whole{.strength = 1, .tone = 1, .color = 1, .limit = 4, .neutral_reach = 0.03F, .protected_reach = 0.1F};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto flat = [](std::array<float, 4> color) static { return [color](std::uint32_t, std::uint32_t) { return color; }; };

constexpr auto halves = [](std::uint32_t x, std::uint32_t) static { return x < side / 2U ? cool : warm; };

auto oklab_of(const std::array<float, 4>& color) -> packed_float3 { return shading_rgb_to_oklab({.x = color[0], .y = color[1], .z = color[2]}); }

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Each region takes the color of the part of its reference a matte picks, the one without a matte takes the rest, and what is kept stays", "[gpu][color]") {
    constexpr std::array scene{0.3F, 0.2F, 0.1F, 1.0F};
    constexpr std::array regions{imaging_match_region{.change = whole, .references = 1}, imaging_match_region{.change = whole, .references = 1}};
    const imaging_match match{.fit = fit, .regions = regions.data(), .region_count = regions.size()};
    @autoreleasepool {
        const test::metal::Operation_stage stage{side, side};
        const auto left_half = stage.plane([](std::uint32_t x, std::uint32_t) static { return std::array{x < side / 2U ? 1.0F : 0.0F, 0.0F, 0.0F, 1.0F}; });
        const auto last_row = stage.plane([](std::uint32_t, std::uint32_t y) static { return std::array{y == side - 1U ? 1.0F : 0.0F, 0.0F, 0.0F, 1.0F}; });
        const auto shown = stage.picture(imaging_match_plan,
            match,
            imaging_match_role_picture,
            {{imaging_match_role_scene, stage.plane(flat(scene))},
                {imaging_match_role_kept, last_row},
                {imaging_match_role_mattes, left_half},
                {imaging_match_role_references, stage.plane(halves)},
                {imaging_match_role_reference_mattes, left_half},
                {imaging_match_role_references + 1U, stage.plane(flat(warm))}});
        CHECK_THAT(shown.front(), Catch::Matchers::RangeEquals(cool, test::Tolerance{0.05}));
        CHECK_THAT(shown[side - 1U], Catch::Matchers::RangeEquals(warm, test::Tolerance{0.05}));
        CHECK_THAT(shown.back(), Catch::Matchers::RangeEquals(scene, test::Tolerance{1e-5}));
    }
}

TEST_CASE("A gray card arrives at its own color past every protection", "[gpu][color]") {
    constexpr float everywhere = std::numeric_limits<float>::infinity();
    constexpr std::array card{0.21F, 0.18F, 0.14F, 1.0F};
    constexpr std::array gray{0.18F, 0.18F, 0.18F, 1.0F};
    imaging_match_region region{.change = whole, .references = 1, .anchors = 1};
    region.change.neutral_protection = 1;
    region.change.neutral_reach = 1;
    const Imaging_color_move anchor{.from = oklab_of(card), .to = oklab_of(gray), .reach = {.x = everywhere, .y = everywhere, .z = everywhere}};
    const imaging_match match{.fit = fit, .regions = &region, .region_count = 1, .anchors = &anchor, .anchor_count = 1};
    @autoreleasepool {
        const test::metal::Operation_stage stage{side, side};
        const auto shown =
            stage.picture(imaging_match_plan, match, imaging_match_role_picture, {{imaging_match_role_scene, stage.plane(flat(card))}, {imaging_match_role_references, stage.plane(halves)}});
        CHECK_THAT(shown.front(), Catch::Matchers::RangeEquals(gray, test::Tolerance{1e-3}));
    }
}

}
