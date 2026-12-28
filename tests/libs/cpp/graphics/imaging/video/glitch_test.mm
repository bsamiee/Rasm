#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <initializer_list>
#include <ranges>
#include <vector>

#include "graphics/imaging/masks/chains.hpp"
#include "metal/operation.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/video/glitch.h"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/motion.h"
}

namespace {

using Catch::Matchers::RangeEquals;
using Catch::Matchers::WithinAbs;
using test::metal::Operation_stage;
using test::metal::Supplied;

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr metal_scatter_parameters covering{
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

constexpr Glitch intact{
    .blocks = covering,
    .heading = {1.0F, 0.0F},
    .follow = {.x = 1.0F, .y = 1.0F, .z = 1.0F},
    .light = {.rgb = {.x = 0.25F, .y = 0.625F, .z = 0.125F}},
    .aspect = 1.0F,
    .wrap = metal_wrap_mode_code_clamp
};

auto places(std::uint32_t x, std::uint32_t y) -> std::array<float, 4> { return {static_cast<float>(x), static_cast<float>(y), 0.0F, 1.0F}; }

auto torn(const Operation_stage& stage, const imaging_glitch& glitch, std::initializer_list<Supplied> given, imaging_glitch_role role = imaging_glitch_role_torn) {
    return stage.picture(imaging_glitch_plan, glitch, role, given);
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Blocks go along the motion of another clip where it is fast, and leave the picture whole where it is slow", "[gpu][media]") {
    constexpr std::uint32_t side = 32U;
    @autoreleasepool {
        const Operation_stage stage{side, side};
        auto glitch = intact;
        glitch.layout = imaging_glitch_layout_nested;
        glitch.motion = motion_field_displacement(0.5F);
        glitch.carried = 0.25F;
        glitch.speeds = {0.05F, 0.1F};
        const auto motion = stage.plane(
            {.width = side / 2U, .height = side / 2U}, [](std::uint32_t x, std::uint32_t) static { return x < side / 4U ? std::array{2.0F, -3.0F, 1.0F, 0.0F} : std::array{0.1F, 0.0F, 1.0F, 0.0F}; });
        const auto pixels = torn(stage, {.glitch = glitch, .fields = nullptr}, {{imaging_glitch_role_picture, stage.plane(places)}, {imaging_glitch_role_motion, motion}});
        std::ranges::for_each(std::views::indices(side * side), [&](std::uint32_t at) {
            const auto x = at % side;
            const auto y = at / side;
            CAPTURE(x, y);
            CHECK_THAT(pixels[at], RangeEquals(x < side / 2U ? places(std::max(x, 2U) - 2U, std::min(y + 3U, side - 1U)) : places(x, y), test::Tolerance{1e-4}));
        });
    }
}

TEST_CASE("Damage bends color where a picture puts its blocks, and leaves luma and opacity", "[gpu][media]") {
    constexpr std::uint32_t width = 32U;
    constexpr std::uint32_t height = 8U;
    constexpr std::array signal{0.375F, 0.1875F, 0.5625F, 0.75F};
    const auto layout = GENERATE(imaging_glitch_layout_scattered, imaging_glitch_layout_nested);
    CAPTURE(layout);
    @autoreleasepool {
        const Operation_stage stage{width, height};
        const auto dense = [](std::uint32_t x) static { return x < width / 2U; };
        auto glitch = intact;
        glitch.blocks.size = 0.125F;
        glitch.blocks.separation = glitch.blocks.spacing;
        glitch.layout = layout;
        glitch.chroma = 1.0F;
        glitch.stops = 4.0F;
        const auto half = stage.plane([&](std::uint32_t x, std::uint32_t) { return std::array{dense(x) ? 1.0F : 0.0F, 0.0F, 0.0F, 1.0F}; });
        const auto shares = imaging::picture_field(half);
        const field_node node{.type = field_kind_picture, .control_count = 0U, .record = &shares, .controls = nullptr};
        const field_control density{
            .response = {},
            .field = 1U,
            .lane = field_lane_x,
            .reach = field_reach_element,
            .offset = offsetof(Glitch, blocks) + offsetof(metal_scatter_parameters, density),
            .lanes = 1U,
            .scalar = parameter_scalar_float32
        };
        const auto chain = imaging::lowered({.fields = &node, .field_count = 1U, .controls = &density, .control_count = 1U, .extent = {float{width}, float{height}}}, &glitch);
        const auto bent = torn(stage,
            {.glitch = glitch, .fields = chain.data()},
            {{imaging_glitch_role_picture, stage.plane([&](std::uint32_t, std::uint32_t) { return signal; })}, {imaging_glitch_role_followed, half}});
        const auto luma = [&](const std::array<float, 4>& color) { return (glitch.light.rgb.x * color[0]) + (glitch.light.rgb.y * color[1]) + (glitch.light.rgb.z * color[2]); };
        std::ranges::for_each(std::views::indices(width * height), [&](std::uint32_t at) {
            const auto x = at % width;
            CAPTURE(x, at / width);
            const auto apart = std::abs(bent[at][0] - signal[0]) + std::abs(bent[at][1] - signal[1]) + std::abs(bent[at][2] - signal[2]);
            const bool seam = std::min(x, width - x) < 3U || std::max(x, width / 2U) - std::min(x, width / 2U) < 3U;
            CHECK((seam || (apart > 1e-4F) == dense(x)));
            CHECK_THAT(double{luma(bent[at])}, WithinAbs(double{luma(signal)}, 1e-6));
            CHECK_THAT(double{bent[at][3]}, WithinAbs(double{signal[3]}, 1e-6));
        });
    }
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
        const Operation_stage stage{scale * side, scale * side};
        return torn(stage, {.glitch = glitch, .fields = nullptr}, {{imaging_glitch_role_picture, stage.plane(places)}}, imaging_glitch_role_moves);
    };
    @autoreleasepool {
        const auto small = moved(1U);
        const auto large = moved(2U);
        CHECK(std::ranges::adjacent_find(small, std::ranges::not_equal_to{}) != small.end());
        std::ranges::for_each(std::views::indices(side * side), [&](std::uint32_t at) {
            const auto x = at % side;
            const auto y = at / side;
            CAPTURE(x, y);
            const auto& move = large[(std::size_t{y} * 4U * side) + (2U * x)];
            CHECK_THAT(small[at], RangeEquals(std::array{move[0] / 2.0F, move[1] / 2.0F, move[2], move[3]}, test::Tolerance{1e-4}));
        });
    }
}

TEST_CASE("A picture torn in whole steps holds no color it did not have", "[gpu][media]") {
    constexpr std::uint32_t side = 32U;
    @autoreleasepool {
        const Operation_stage stage{side, side};
        auto glitch = intact;
        glitch.shift = {0.13F, 0.07F};
        glitch.torn = 0.5F;
        glitch.ragged = 0.21F;
        glitch.strip = 0.05F;
        glitch.band = 0.2F;
        glitch.drift = 0.06F;
        glitch.snap = 0.07F;
        glitch.blocks.density = 0.4F;
        glitch.blocks.size = 0.125F;
        glitch.wrap = metal_wrap_mode_code_periodic;
        const auto whole = std::views::indices(side * side) | std::views::transform([](std::uint32_t at) static { return places(at % side, at / side); }) | std::ranges::to<std::vector>();
        const auto pixels = torn(stage, {.glitch = glitch, .fields = nullptr}, {{imaging_glitch_role_picture, stage.plane(places)}});
        CHECK(pixels != whole);
        CHECK(std::ranges::all_of(pixels, [&](const std::array<float, 4>& color) { return std::ranges::contains(whole, color); }));
    }
}
