#import <Metal/Metal.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cstdint>
#include <functional>
#include <numbers>
#include <ranges>
#include <utility>
#include <vector>

#include "columns.hpp"
#include "metal/image.hpp"
#include "metal/operation.hpp"

extern "C" {
#include "graphics/charts/frame.h"
#include "graphics/charts/marks.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/value_scale.h"
}

namespace graphics::charts {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

using imaging::Image;
using imaging::with_image;

constexpr std::uint32_t side = 64U;

auto channel(float number) -> chart_channel { return {.column = constant(number), .scale = value_scale_between(0, 1)}; }

auto even() -> chart_frame { return {.across = value_scale_between(0, side), .up = value_scale_between(0, side), .extent = {side, side}, .sweep = 1}; }

auto page() -> chart_page { return chart_page_flat(side, side, shading_color_encoding{}); }

auto marked(chart_column across, chart_column up, float radius) -> chart_marks {
    return {
        .frame = even(),
        .page = page(),
        .rows = {.across = across, .up = up, .shape = constant(0), .radius = channel(radius), .turn = channel(0), .color = channel(1), .opacity = channel(1)},
        .progress = 1,
        .shapes = 1
    };
}

auto ink_of(const Image& image, test::metal::Render_draw draw) -> float {
    const id<MTLTexture> colors = test::metal::checked(image.gpu.texture(image.extent, MTLPixelFormatRGBA32Float, MTLTextureUsageRenderTarget));
    draw.targets.resize(1U);
    draw.primitive = MTLPrimitiveTypeTriangleStrip;
    draw.vertex_count = 4U;
    const std::array<test::metal::Step, 1> steps{test::metal::Render_pass{.colors = {{.texture = colors}}, .draws = {std::move(draw)}}};
    return std::ranges::fold_left(image.read(colors, steps) | std::views::transform([](const std::array<float, 4>& pixel) static { return pixel[3]; }), 0.0F, std::plus{});
}

auto bar_ink(const chart_frame& frame, std::array<float, 4> interval, packed_float2 least) -> float {
    return with_image(side, side, [&](const Image& image) {
        const id<MTLBuffer> bars = image.uniform(chart_bars{
            .frame = frame,
            .page = page(),
            .rows =
                {.across_low = constant(interval[0]),
                    .across_high = constant(interval[1]),
                    .up_low = constant(interval[2]),
                    .up_high = constant(interval[3]),
                    .color = channel(1),
                    .opacity = channel(1)},
            .edge = {.least = least},
            .progress = 1
        });
        return ink_of(image, {.vertex_entry = "chart_bars_vertex", .fragment_entry = "chart_bars_fragment", .vertex_buffers = {{.buffer = bars}}, .fragment_buffers = {{.buffer = bars}}});
    });
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Marks of one size leave the same ink whatever their shape, down to less than a pixel", "[gpu]") {
    const auto shape = GENERATE(chart_shape{.aspect = 1},
        chart_shape{.corners = 3, .aspect = 1},
        chart_shape{.corners = 4, .aspect = 1, .turn = std::numbers::pi_v<float> / 4},
        chart_shape{.corners = 5, .inset = 0.4F, .aspect = 1},
        chart_shape{.arm = 0.3F, .aspect = 1},
        chart_shape{.aspect = 2.5F});
    const auto radius = GENERATE(0.3F, 1.2F, 9.0F);
    CAPTURE(shape.corners, shape.inset, shape.arm, shape.aspect, radius);
    const float ink = with_image(side, side, [&](const Image& image) {
        const id<MTLBuffer> marks = image.uniform(marked(constant(20.3F), constant(31.8F), radius));
        const id<MTLBuffer> shapes = image.uniform(shape);
        return ink_of(image,
            {.vertex_entry = "chart_marks_vertex",
                .fragment_entry = "chart_marks_fragment",
                .vertex_buffers = {{.index = 0, .buffer = marks}, {.index = 1, .buffer = shapes}, {.index = 3, .buffer = image.uniform(0U)}},
                .fragment_buffers = {{.index = 0, .buffer = marks}, {.index = 1, .buffer = shapes}}});
    });
    CHECK_THAT(ink, Catch::Matchers::WithinRel(std::numbers::pi * radius * radius, 0.08));
}

TEST_CASE("Only marks in view are listed, in the order of their rows", "[gpu]") {
    const test::metal::Operation_stage stage{side, side};
    const id<MTLBuffer> numbers = stage.buffer(std::to_array<std::array<float, 2>>({{32, 32}, {-20, 32}, {-3, 32}, {32, 90}, {60, 60}}));
    constexpr chart_shape disk{.aspect = 1};
    chart_marks_drawing drawing{.marks = marked(column(numbers, 0, 2), column(numbers, 1, 2), 5), .shapes = &disk};
    drawing.marks.count = 5U;
    auto rows = stage.items<std::uint32_t>(chart_marks_plan, drawing, chart_marks_role_rows, drawing.marks.count, {}, {numbers});
    rows.resize(3U);
    CHECK(rows == std::vector{0U, 2U, 4U});
    CHECK(stage.items<std::uint32_t>(chart_marks_plan, drawing, chart_marks_role_counts, 4U, {}, {numbers}) == std::vector{4U, 3U, 0U, 0U});
}

TEST_CASE("A bar in a round frame covers its share of the ring between its two radii", "[gpu]") {
    const auto [start, share] = GENERATE(table<float, float>({{0.0F, 0.25F}, {0.3F, 0.6F}, {0.0F, 1.0F}}));
    CAPTURE(start, share);
    const chart_frame dial{
        .across = value_scale_between(0, 1),
        .up = value_scale_between(0, 1),
        .origin = {side / 2.0F, side / 2.0F},
        .extent = {12, 28},
        .start = -1,
        .sweep = 2 * std::numbers::pi_v<float>,
        .layout = chart_layout_round
    };
    CHECK_THAT(bar_ink(dial, {start, start + share, 0, 1}, {}), Catch::Matchers::WithinRel(std::numbers::pi * ((28.0 * 28.0) - (12.0 * 12.0)) * share, 0.01));
}

TEST_CASE("A bar of no length draws a line as thin as asked", "[gpu]") { CHECK_THAT(bar_ink(even(), {10, 50, 20.5F, 20.5F}, {0, 1}), Catch::Matchers::WithinRel(40.0, 0.01)); }

}
