#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <array>
#include <cstdint>
#include <limits>
#include <ranges>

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

constexpr std::uint32_t side = 8U;
constexpr std::array scene_color{0.3F, 0.2F, 0.1F, 1.0F};
constexpr std::array cool{0.12F, 0.2F, 0.45F, 1.0F};
constexpr std::array warm{0.6F, 0.35F, 0.2F, 1.0F};
constexpr imaging_match_fit fit{.rounds = 32, .side = 17, .smoothing = 0, .seed = 3, .adaptation = 1, .span = 1.25F, .clipping = 1, .peak = 1};
constexpr Color_match whole{.strength = 1, .tone = 1, .color = 1, .limit = 4, .neutral_protection = 0, .neutral_reach = 0.03F, .protected_color = {}, .protected_reach = 0.1F, .protection = 0};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto flat = [](std::array<float, 4> color) static { return [color](std::uint32_t, std::uint32_t) { return color; }; };

constexpr auto halves = [](std::uint32_t x, std::uint32_t) static { return x < side / 2U ? cool : warm; };

constexpr auto left_half = [](std::uint32_t x, std::uint32_t) static { return std::array{x < side / 2U ? 1.0F : 0.0F, 0.0F, 0.0F, 1.0F}; };

auto oklab_of(std::array<float, 4> color) -> packed_float3 { return shading_rgb_to_oklab({.x = color[0], .y = color[1], .z = color[2]}); }

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Each region takes the color of the part of its reference a matte picks, the one without a matte takes the rest, and what is kept stays", "[gpu][color]") {
    constexpr std::array regions{imaging_match_region{.change = whole, .references = 1, .anchors = 0}, imaging_match_region{.change = whole, .references = 1, .anchors = 0}};
    const imaging_match match{.fit = fit, .regions = regions.data(), .region_count = regions.size(), .anchors = nullptr, .anchor_count = 0};
    constexpr auto lowest = [](std::uint32_t, std::uint32_t y) static { return std::array{y == side - 1U ? 1.0F : 0.0F, 0.0F, 0.0F, 1.0F}; };
    @autoreleasepool {
        const test::metal::Operation_stage stage{side, side};
        const auto shown = stage.picture(imaging_match_plan,
            match,
            imaging_match_role_picture,
            {{.role = imaging_match_role_scene, .object = stage.plane(flat(scene_color))},
                {.role = imaging_match_role_kept, .object = stage.plane(lowest)},
                {.role = imaging_match_role_mattes, .object = stage.plane(left_half)},
                {.role = imaging_match_role_references, .object = stage.plane(halves)},
                {.role = imaging_match_role_reference_mattes, .object = stage.plane(left_half)},
                {.role = imaging_match_role_references + 1U, .object = stage.plane(flat(warm))}});
        CHECK_THAT(shown[0], Catch::Matchers::RangeEquals(cool, test::Tolerance{0.05}));
        CHECK_THAT(shown[side - 1U], Catch::Matchers::RangeEquals(warm, test::Tolerance{0.05}));
        CHECK_THAT(shown[side * side - 1U], Catch::Matchers::RangeEquals(scene_color, test::Tolerance{1e-5}));
    }
}

TEST_CASE("A gray card arrives at its own color past every protection", "[gpu][color]") {
    constexpr float everywhere = std::numeric_limits<float>::infinity();
    constexpr std::array card{0.21F, 0.18F, 0.14F, 1.0F};
    constexpr std::array gray{0.18F, 0.18F, 0.18F, 1.0F};
    auto guarded = whole;
    guarded.neutral_protection = 1;
    guarded.neutral_reach = 1;
    const std::array regions{imaging_match_region{.change = guarded, .references = 1, .anchors = 1}};
    const std::array anchors{Imaging_color_move{.from = oklab_of(card), .to = oklab_of(gray), .reach = {.x = everywhere, .y = everywhere, .z = everywhere}}};
    const imaging_match match{.fit = fit, .regions = regions.data(), .region_count = regions.size(), .anchors = anchors.data(), .anchor_count = anchors.size()};
    @autoreleasepool {
        const test::metal::Operation_stage stage{side, side};
        const auto shown = stage.picture(imaging_match_plan,
            match,
            imaging_match_role_picture,
            {{.role = imaging_match_role_scene, .object = stage.plane(flat(card))}, {.role = imaging_match_role_references, .object = stage.plane(halves)}});
        CHECK_THAT(shown[0], Catch::Matchers::RangeEquals(gray, test::Tolerance{1e-3}));
    }
}

}
}
