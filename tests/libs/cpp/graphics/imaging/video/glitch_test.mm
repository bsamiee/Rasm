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
#include <ranges>
#include <span>
#include <vector>

#include "graphics/imaging/masks/chains.hpp"
#include "metal/operation.hpp"
#include "testing/tolerance.hpp"

extern "C" {
#include "graphics/imaging/video/glitch.h"
#include "graphics/shading/motion.h"
}

namespace {

using Catch::Matchers::RangeEquals;
using Catch::Matchers::WithinAbs;
using test::metal::Operation_stage;
using test::metal::Picture_size;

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

struct Cell {
    std::uint32_t left;
    std::uint32_t top;
    std::uint32_t side;
};

auto parts(const std::vector<std::array<float, 4>>& moves, std::uint32_t width, Cell cell) -> std::vector<std::uint32_t> {
    const auto row = [&](std::uint32_t y) { return std::span{moves}.subspan((std::size_t{y} * width) + cell.left, cell.side); };
    const auto alike = [&](std::uint32_t y) { return std::ranges::all_of(row(y), [&](const auto& move) { return move == row(cell.top).front(); }); };
    const bool whole = std::ranges::all_of(std::views::iota(cell.top, cell.top + cell.side), alike);
    const auto half = cell.side / 2U;
    const auto quarters = std::array{Cell{cell.left, cell.top, half}, Cell{cell.left + half, cell.top, half}, Cell{cell.left, cell.top + half, half}, Cell{cell.left + half, cell.top + half, half}};
    return whole || half == 0U ? std::vector{cell.side} : quarters | std::views::transform([&](Cell part) { return parts(moves, width, part); }) | std::views::join | std::ranges::to<std::vector>();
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
        const auto torn = stage.picture(imaging_glitch_plan,
            imaging_glitch{.glitch = glitch, .fields = nullptr},
            imaging_glitch_role_torn,
            {{.role = imaging_glitch_role_picture,
                .object = stage.plane([](std::uint32_t x, std::uint32_t y) static { return std::array{static_cast<float>(x), static_cast<float>(x), static_cast<float>(y), 1.0F}; })}});
        const auto inner = std::views::iota(margin, side - margin);
        std::ranges::for_each(std::views::cartesian_product(inner, inner), [&](const auto& place) {
            const auto [y, x] = place;
            CAPTURE(x, y);
            const auto share = 1.0F - (smear / 2.0F);
            const std::array expected{static_cast<float>(x) - (share * across), static_cast<float>(x), static_cast<float>(y) + (share * down / 2.0F), 1.0F};
            CHECK_THAT(torn[(std::size_t{y} * side) + x], RangeEquals(expected, test::Tolerance{1e-5}));
        });
    }
}

TEST_CASE("Damage bends color where blocks may stand alone, and leaves luma and opacity", "[gpu][media]") {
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
        const id<MTLTexture> half = stage.plane([&](std::uint32_t x, std::uint32_t) { return std::array{dense(x) ? 1.0F : 0.0F, 0.0F, 0.0F, 1.0F}; });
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
        const auto torn = stage.picture(imaging_glitch_plan,
            imaging_glitch{.glitch = glitch, .fields = chain.data()},
            imaging_glitch_role_torn,
            {{.role = imaging_glitch_role_picture, .object = stage.plane([&](std::uint32_t, std::uint32_t) { return signal; })}, {.role = imaging_glitch_role_followed, .object = half}});
        const auto luma = [&](const auto& color) { return (glitch.light.rgb.x * color[0]) + (glitch.light.rgb.y * color[1]) + (glitch.light.rgb.z * color[2]); };
        std::ranges::for_each(std::views::indices(width * height), [&](std::uint32_t at) {
            const auto x = at % width;
            CAPTURE(x, at / width);
            const auto apart = [&](std::size_t channel) { return std::abs(torn[at][channel] - signal[channel]); };
            const bool seam = std::min(x, width - x) < 3U || std::max(x, width / 2U) - std::min(x, width / 2U) < 3U;
            CHECK((seam || (apart(0U) + apart(1U) + apart(2U) > 1e-4F) == dense(x)));
            CHECK_THAT(double{luma(torn[at])}, WithinAbs(double{luma(signal)}, 1e-6));
            CHECK_THAT(double{torn[at][3]}, WithinAbs(double{signal[3]}, 1e-6));
        });
    }
}

TEST_CASE("A block goes along the motion under its center and a strip along its lines, by a motion picture of any size", "[gpu][media]") {
    constexpr std::uint32_t side = 32U;
    constexpr std::uint32_t margin = 8U;
    const bool strips = GENERATE(false, true);
    const auto halved = GENERATE(1U, 2U);
    CAPTURE(strips, halved);
    @autoreleasepool {
        const Operation_stage stage{side, side};
        auto glitch = intact;
        glitch.motion = motion_field_displacement(0.5F);
        glitch.carried = 0.25F;
        glitch.blocks.gain = strips ? 0.0F : 1.0F;
        glitch.torn = strips ? 1.0F : 0.0F;
        glitch.strip = 0.125F;
        const auto torn = stage.picture(imaging_glitch_plan,
            imaging_glitch{.glitch = glitch, .fields = nullptr},
            imaging_glitch_role_torn,
            {{.role = imaging_glitch_role_picture, .object = stage.plane(places)},
                {.role = imaging_glitch_role_motion, .object = stage.plane(Picture_size{.width = side / halved, .height = side / halved}, [&](std::uint32_t, std::uint32_t) {
                     return std::array{4.0F / static_cast<float>(halved), -6.0F / static_cast<float>(halved), 1.0F, 0.0F};
                 })}});
        const auto inner = std::views::iota(margin, side - margin);
        std::ranges::for_each(std::views::cartesian_product(inner, inner), [&](const auto& place) {
            const auto [y, x] = place;
            CAPTURE(x, y);
            const std::array expected{static_cast<float>(x) - 2.0F, static_cast<float>(y) + (strips ? 0.0F : 3.0F), 0.0F, 1.0F};
            CHECK_THAT(torn[(std::size_t{y} * side) + x], RangeEquals(expected, test::Tolerance{1e-4}));
        });
    }
}

TEST_CASE("Blocks break where the motion is fast and stay whole where it stands", "[gpu][media]") {
    constexpr std::uint32_t side = 32U;
    @autoreleasepool {
        const Operation_stage stage{side, side};
        auto glitch = intact;
        glitch.layout = imaging_glitch_layout_nested;
        glitch.motion = motion_field_displacement(1.0F);
        glitch.shift = {0.25F, 0.25F};
        glitch.speeds = {0.05F, 0.1F};
        const auto moves = stage.picture(imaging_glitch_plan,
            imaging_glitch{.glitch = glitch, .fields = nullptr},
            imaging_glitch_role_moves,
            {{.role = imaging_glitch_role_picture, .object = stage.plane(places)},
                {.role = imaging_glitch_role_motion, .object = stage.plane([](std::uint32_t x, std::uint32_t) static { return std::array{x < side / 2U ? 8.0F : 0.0F, 0.0F, 1.0F, 0.0F}; })}});
        std::ranges::for_each(std::views::indices(side * side), [&](std::uint32_t at) {
            CAPTURE(at % side, at / side);
            CHECK((moves[at][0] != 0.0F || moves[at][1] != 0.0F) == (at % side < side / 2U));
        });
    }
}

TEST_CASE("Nested blocks divide one grid in four again and again, and none lies over another", "[gpu][media]") {
    constexpr std::uint32_t side = 128U;
    constexpr std::uint32_t widest = 32U;
    @autoreleasepool {
        const Operation_stage stage{side, side};
        auto glitch = intact;
        glitch.layout = imaging_glitch_layout_nested;
        glitch.divided = 0.5F;
        glitch.shift = {0.25F, 0.25F};
        glitch.blocks.spacing = 1.0F / 16.0F;
        glitch.blocks.levels = 3U;
        const auto moves =
            stage.picture(imaging_glitch_plan, imaging_glitch{.glitch = glitch, .fields = nullptr}, imaging_glitch_role_moves, {{.role = imaging_glitch_role_picture, .object = stage.plane(places)}});
        const auto corners = std::views::indices(side / widest);
        const auto sizes = std::views::cartesian_product(corners, corners)
                           | std::views::transform([&](const auto& corner) { return parts(moves, side, {.left = std::get<1>(corner) * widest, .top = std::get<0>(corner) * widest, .side = widest}); })
                           | std::views::join
                           | std::ranges::to<std::vector>();
        CHECK(std::ranges::min(sizes) == widest / 4U);
        CHECK(std::ranges::contains(sizes, widest));
        CHECK(std::ranges::contains(sizes, widest / 2U));
    }
}

TEST_CASE("Even strips are slices of one width that slide as far at every size of the picture", "[gpu][media]") {
    constexpr std::uint32_t slices = 8U;
    const auto slid = [](std::uint32_t side) static {
        const Operation_stage stage{side, side};
        auto glitch = intact;
        glitch.torn = 1.0F;
        glitch.ragged = 0.25F;
        glitch.strip = 1.0F / slices;
        glitch.evenness = 1.0F;
        const auto moves =
            stage.picture(imaging_glitch_plan, imaging_glitch{.glitch = glitch, .fields = nullptr}, imaging_glitch_role_moves, {{.role = imaging_glitch_role_picture, .object = stage.plane(places)}});
        return std::views::indices(slices) | std::views::transform([&](std::uint32_t slice) {
            const auto rows = std::views::iota(slice * side / slices, (slice + 1U) * side / slices);
            const auto first = moves[std::size_t{rows.front()} * side][0];
            CAPTURE(side, slice);
            CHECK(std::ranges::all_of(rows, [&](std::uint32_t row) { return moves[(std::size_t{row} * side) + (row % side)][0] == first; }));
            return first / static_cast<float>(side);
        }) | std::ranges::to<std::vector>();
    };
    @autoreleasepool {
        const auto small = slid(32U);
        CHECK_THAT(slid(64U), RangeEquals(small, test::Tolerance{1e-5}));
        CHECK(std::ranges::adjacent_find(small) == small.end());
    }
}

TEST_CASE("A picture torn twice in whole steps holds no color it did not have", "[gpu][media]") {
    constexpr std::uint32_t side = 64U;
    @autoreleasepool {
        const Operation_stage stage{side, side};
        auto glitch = intact;
        glitch.shift = {0.13F, 0.07F};
        glitch.torn = 0.5F;
        glitch.ragged = 0.21F;
        glitch.strip = 0.05F;
        glitch.band = 0.2F;
        glitch.drift = 0.06F;
        glitch.snap = 0.03F;
        glitch.blocks.density = 0.4F;
        glitch.blocks.size = 0.125F;
        glitch.wrap = metal_wrap_mode_code_periodic;
        const auto torn_from = [&](id<MTLTexture> picture) {
            return stage.picture(imaging_glitch_plan, imaging_glitch{.glitch = glitch, .fields = nullptr}, imaging_glitch_role_torn, {{.role = imaging_glitch_role_picture, .object = picture}});
        };
        const auto once = torn_from(stage.plane(places));
        const auto twice = torn_from(stage.plane([&](std::uint32_t x, std::uint32_t y) { return once[(std::size_t{y} * side) + x]; }));
        CHECK(once != twice);
        const auto whole = [](float lane) static { return lane == std::rint(lane) && lane >= 0.0F && lane < side; };
        CHECK(std::ranges::all_of(twice, [&](const auto& color) { return whole(color[0]) && whole(color[1]) && color[2] == 0.0F && color[3] == 1.0F; }));
    }
}

TEST_CASE("Tone that wraps runs through its range as often as stated along an even ramp", "[gpu][media]") {
    constexpr std::uint32_t side = 64U;
    constexpr float wraps = 4.0F;
    const auto fall = GENERATE(0.0F, 0.5F);
    CAPTURE(fall);
    @autoreleasepool {
        const Operation_stage stage{side, side};
        auto glitch = intact;
        glitch.layout = imaging_glitch_layout_nested;
        glitch.wraps = wraps;
        glitch.fall = fall;
        const auto torn = stage.picture(imaging_glitch_plan,
            imaging_glitch{.glitch = glitch, .fields = nullptr},
            imaging_glitch_role_torn,
            {{.role = imaging_glitch_role_picture, .object = stage.plane([](std::uint32_t x, std::uint32_t) static {
                  const auto light = (static_cast<float>(x) + 0.5F) / static_cast<float>(side);
                  return std::array{light, light, light, 1.0F};
              })}});
        const auto beside_drop = [](std::uint32_t x) static { return x % 16U == 0U || x % 16U == 15U; };
        std::ranges::for_each(std::views::indices(side) | std::views::filter(std::not_fn(beside_drop)), [&](std::uint32_t x) {
            CAPTURE(x);
            const auto run = std::fmod(wraps * (static_cast<float>(x) + 0.5F) / static_cast<float>(side), 1.0F);
            const auto expected = fall > 0.0F ? 1.0F - std::abs((2.0F * run) - 1.0F) : run;
            CHECK_THAT(double{torn[(std::size_t{side / 2U} * side) + x][1]}, WithinAbs(double{expected}, 0.01));
        });
    }
}
