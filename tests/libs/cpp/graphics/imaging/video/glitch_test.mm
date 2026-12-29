#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <initializer_list>
#include <ranges>
#include <span>

#include "graphics/imaging/masks/chains.hxx"
#include "graphics/imaging/video/glitch.h"
#include "graphics/shading/fields/control.h"
#include "metal/chains.hxx"
#include "metal/operation.hxx"
#include "testing/tolerance.hxx"

namespace {

using Catch::Matchers::RangeEquals;
using Catch::Matchers::WithinAbs;
using test::metal::Operation_stage;
using test::metal::Supplied;

// --- [FIXTURES] ------------------------------------------------------------------------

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

auto places(std::uint32_t x, std::uint32_t y) -> std::array<float, 4> { return {static_cast<float>(x), static_cast<float>(y), 0.0F, 1.0F}; }

auto torn(const Operation_stage& stage, const imaging_glitch& glitch, std::initializer_list<Supplied> given, imaging_glitch_role role = imaging_glitch_role_torn) {
    return stage.picture(imaging_glitch_plan, glitch, role, given);
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Split channels read their picture at their own lean, streaks at the mean of theirs, and no damage returns it", "[gpu][media]") {
    constexpr std::uint32_t side = 16U;
    constexpr std::uint32_t margin = 4U;
    const auto [across, down] = GENERATE(table<float, float>({{0.0F, 0.0F}, {3.0F, -2.0F}}));
    const auto smear = GENERATE(0.0F, 0.5F, 1.0F);
    CAPTURE(across, down, smear);
    @autoreleasepool {
        const Operation_stage stage{side, side};
        auto glitch = intact;
        glitch.split = {across / side, down / side};
        glitch.lean = {.x = 1.0F, .y = 0.0F, .z = -0.5F};
        glitch.smear = smear;
        const auto picture = stage.plane([](std::uint32_t x, std::uint32_t y) static { return std::array{static_cast<float>(x), static_cast<float>(x), static_cast<float>(y), 1.0F}; });
        const auto shown = torn(stage, {.glitch = glitch, .fields = nullptr, .pixels = codes}, {{.role = imaging_glitch_role_picture, .object = picture}});
        constexpr auto inner = side - 2U * margin;
        std::ranges::for_each(std::views::indices(inner * inner), [&](std::uint32_t at) {
            const auto x = margin + at % inner;
            const auto y = margin + at / inner;
            CAPTURE(x, y);
            const float share = 1.0F - smear / 2.0F;
            const std::array expected{static_cast<float>(x) - share * across, static_cast<float>(x), static_cast<float>(y) + share * down / 2.0F, 1.0F};
            CHECK_THAT(shown[y * side + x], RangeEquals(expected, test::Tolerance{1e-5}));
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
            .offset = offsetof(imaging_glitch_settings, blocks) + offsetof(shading_scatter_settings, density),
            .lanes = 1U,
            .scalar = parameter_scalar_float32
        };
        const auto chain =
            imaging::lowered({.fields = &node, .field_count = 1U, .controls = &density, .control_count = 1U, .extent = {float{width}, float{height}}}, std::as_writable_bytes(std::span{&glitch, 1UZ}));
        const auto bent = torn(stage,
            {.glitch = glitch, .fields = chain.data(), .pixels = codes},
            {{.role = imaging_glitch_role_picture, .object = stage.plane([&](std::uint32_t, std::uint32_t) { return signal; })}, {.role = imaging_glitch_role_followed, .object = half}});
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
        return torn(stage, {.glitch = glitch, .fields = nullptr, .pixels = codes}, {{.role = imaging_glitch_role_picture, .object = stage.plane(places)}}, imaging_glitch_role_moves);
    };
    @autoreleasepool {
        const auto small = moved(1U);
        const auto large = moved(2U);
        CHECK(std::ranges::adjacent_find(small, std::ranges::not_equal_to{}) != small.end());
        std::ranges::for_each(std::views::indices(side * side), [&](std::uint32_t at) {
            const auto x = at % side;
            const auto y = at / side;
            CAPTURE(x, y);
            const auto& move = large[(std::size_t{y} * 4U * side) + (2UZ * x)];
            CHECK_THAT(small[at], RangeEquals(std::array{move[0] / 2.0F, move[1] / 2.0F, move[2], move[3]}, test::Tolerance{1e-4}));
        });
    }
}
