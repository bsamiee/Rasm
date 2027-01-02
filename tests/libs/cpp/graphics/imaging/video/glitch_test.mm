#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>

#import <Metal/MTLTexture.h>
#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include "data/parameters/vectors.h"
#include "graphics/imaging/masks/chains.hxx"
#include "graphics/imaging/video/glitch.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/fields/scatter.h"
#include "graphics/shading/textures.h"
#include "metal/operation.hxx"
#include "metal/refusals.hxx"
#include "testing/tolerance.hxx"

namespace {

using Catch::Matchers::RangeEquals;
using Catch::Matchers::WithinAbs;
using test::metal::Operation_stage;

// --- [VALUES] --------------------------------------------------------------------------

constexpr shading_scatter_settings covering{
    .density = 1.0F,
    .size = 1.0F,
    .gain = 1.0F,
    .attractor = 1.0F,
    .ranks = {1, 1, 0, 0},
    .seed = {.seed = 43, .draw = 1024, .stream = 7},
    .spacing = 0.25F,
    .evenness = 1.0F,
    .recession = 1.0F,
    .levels = 1U,
    .layers = 1U
};

constexpr imaging_glitch_settings intact{
    .blocks = covering,
    .heading = {1.0F, 0.0F},
    .follow = {.x = 1.0F, .y = 1.0F, .z = 1.0F},
    .light = {.rgb = {.x = 0.25F, .y = 0.625F, .z = 0.125F}},
    .aspect = 1.0F,
    .wrap = shading_texture_wrap_clamp
};

constexpr shading_color_pixel codes{.encoding = {.primaries = shading_color_primaries_rec709, .transfer = shading_color_transfer_srgb}, .alpha = shading_color_alpha_premultiplied};

// --- [FIXTURES] ------------------------------------------------------------------------

auto torn(const Operation_stage& stage, const imaging_glitch_settings& glitch, id<MTLTexture> picture, imaging_glitch_role role = imaging_glitch_role_torn) {
    return stage.picture(imaging_glitch_plan, imaging_glitch{.glitch = glitch, .pixels = codes}, role, {{.role = imaging_glitch_role_picture, .object = picture}});
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Nested damage needs a nonzero grid spacing", "[media]") {
    auto glitch = intact;
    glitch.layout = imaging_glitch_layout_nested;
    glitch.shift.x = 0.25F;
    glitch.blocks.spacing = 0.0F;
    test::metal::refuses(imaging_glitch_plan, imaging_glitch{.glitch = glitch, .pixels = codes}, "blocks.spacing");
}

TEST_CASE("Split channels read their picture at their own lean, streaks at the mean of theirs, and no damage returns it", "[gpu][media]") {
    constexpr std::uint32_t side = 16U;
    constexpr std::uint32_t margin = 4U;
    const auto [across, down] = GENERATE(table<float, float>({{0.0F, 0.0F}, {3.0F, -2.0F}}));
    const auto smear = GENERATE(0.0F, 0.5F, 1.0F);
    CAPTURE(across, down, smear);
    test::metal::with_stage(side, side, [&](const Operation_stage& stage) {
        auto glitch = intact;
        glitch.split = {across / side, down / side};
        glitch.lean = {.x = 1.0F, .y = 0.0F, .z = -0.5F};
        glitch.smear = smear;
        const auto picture = stage.plane([](std::uint32_t x, std::uint32_t y) static { return std::array{static_cast<float>(x), static_cast<float>(x), static_cast<float>(y), 1.0F}; });
        const auto shown = torn(stage, glitch, picture);
        const float share = 1.0F - smear / 2.0F;
        Operation_stage::each_pixel(
            shown,
            side,
            [&](std::uint32_t x, std::uint32_t y, const auto& pixel) {
                CAPTURE(x, y);
                const std::array expected{static_cast<float>(x) - share * across, static_cast<float>(x), static_cast<float>(y) + share * down / 2.0F, 1.0F};
                CHECK_THAT(pixel, RangeEquals(expected, test::Tolerance{.absolute = 1e-5}));
            },
            margin);
    });
}

TEST_CASE("Damage bends color where a picture puts its blocks, and leaves luma and opacity", "[gpu][media]") {
    constexpr std::uint32_t width = 32U;
    constexpr std::uint32_t height = 8U;
    constexpr std::array signal{0.375F, 0.1875F, 0.5625F, 0.75F};
    const auto layout = GENERATE(imaging_glitch_layout_scattered, imaging_glitch_layout_nested);
    CAPTURE(layout);
    test::metal::with_stage(width, height, [&](const Operation_stage& stage) {
        const auto dense = [](std::uint32_t x) static { return x < width / 2U; };
        auto glitch = intact;
        glitch.blocks.size = 0.125F;
        glitch.blocks.separation = glitch.blocks.spacing;
        glitch.layout = layout;
        glitch.chroma = 1.0F;
        glitch.stops = 4.0F;
        const auto half = stage.plane([&](std::uint32_t x, std::uint32_t) { return std::array{dense(x) ? 1.0F : 0.0F, 0.0F, 0.0F, 1.0F}; });
        const auto chain = imaging::controlled(glitch,
            offsetof(imaging_glitch_settings, blocks) + offsetof(shading_scatter_settings, density),
            imaging::picture_field(half),
            field_reach_element,
            packed_float2{float{width}, float{height}});
        const auto bent = stage.picture(imaging_glitch_plan,
            imaging_glitch{.glitch = glitch, .fields = chain.data(), .pixels = codes},
            imaging_glitch_role_torn,
            {{.role = imaging_glitch_role_picture, .object = stage.solid(signal)}, {.role = imaging_glitch_role_followed, .object = half}});
        const auto luma = [&](const std::array<float, 4>& color) { return (glitch.light.rgb.x * color[0]) + (glitch.light.rgb.y * color[1]) + (glitch.light.rgb.z * color[2]); };
        stage.each_pixel(bent, [&](std::uint32_t x, std::uint32_t y, const std::array<float, 4>& pixel) {
            CAPTURE(x, y);
            const auto apart = std::abs(pixel[0] - signal[0]) + std::abs(pixel[1] - signal[1]) + std::abs(pixel[2] - signal[2]);
            const bool seam = std::min(x, width - x) < 3U || std::max(x, width / 2U) - std::min(x, width / 2U) < 3U;
            CHECK((seam || (apart > 1e-4F) == dense(x)));
            CHECK_THAT(double{luma(pixel)}, WithinAbs(double{luma(signal)}, 1e-6));
            CHECK_THAT(double{pixel[3]}, WithinAbs(double{signal[3]}, 1e-6));
        });
    });
}

TEST_CASE("Blocks and strips fall alike and move as far at every size of the picture", "[gpu][media]") {
    constexpr std::uint32_t side = 32U;
    const auto moved = [](std::uint32_t scale) static {
        auto glitch = intact;
        glitch.layout = imaging_glitch_layout_nested;
        glitch.divided = 0.5F;
        glitch.shift = {0.25F, 0.25F};
        glitch.blocks.spacing = 1.0F / 16.0F;
        glitch.blocks.levels = 3U;
        glitch.torn = 1.0F;
        glitch.ragged = 0.25F;
        glitch.strip = 0.125F;
        glitch.evenness = 1.0F;
        return test::metal::with_stage(scale * side, scale * side, [&](const Operation_stage& stage) {
            const auto places = stage.plane([](std::uint32_t x, std::uint32_t y) static { return std::array{static_cast<float>(x), static_cast<float>(y), 0.0F, 1.0F}; });
            return torn(stage, glitch, places, imaging_glitch_role_moves);
        });
    };
    const auto small = moved(1U);
    const auto large = moved(2U);
    CHECK(std::ranges::adjacent_find(small, std::ranges::not_equal_to{}) != small.end());
    Operation_stage::each_pixel(small, side, [&](std::uint32_t x, std::uint32_t y, const std::array<float, 4>& pixel) {
        CAPTURE(x, y);
        const auto& move = large[(std::size_t{y} * 4U * side) + (2UZ * x)];
        CHECK_THAT(pixel, RangeEquals(std::array{move[0] / 2.0F, move[1] / 2.0F, move[2], move[3]}, test::Tolerance{.absolute = 1e-4}));
    });
}
