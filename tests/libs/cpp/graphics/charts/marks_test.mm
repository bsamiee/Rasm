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
#include <string>
#include <vector>

#include "columns.hpp"
#include "metal/image.hpp"

extern "C" {
#include "graphics/charts/cells.h"
#include "graphics/charts/frame.h"
#include "graphics/charts/marks.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/control.h"
#include "graphics/shading/value_scale.h"
}

namespace imaging {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

constexpr std::uint32_t side = 64;
constexpr std::array white{field_knot{.at = 0, .value = {1, 1, 1, 1}}};

struct Sheet {
    std::vector<std::array<float, 4>> colors;
    std::vector<std::uint32_t> rows;

    auto ink() const -> float {
        return std::ranges::fold_left(colors | std::views::transform([](const std::array<float, 4>& color) static { return color[3]; }), 0.0F, std::plus{});
    }
};

auto page() -> chart_page { return chart_page_flat(side, side, shading_color_encoding{}); }

auto even() -> chart_frame { return {.across = value_scale_between(0, side), .up = value_scale_between(0, side), .origin = {}, .extent = {side, side}, .sweep = 1}; }

auto painted(id<MTLBuffer> knots) -> chart_channel {
    chart_channel color = channel(constant(0));
    color.response = {.knots = {.first = static_cast<const field_knot*>(reinterpret_cast<const void*>(knots.gpuAddress)), .count = 1}, .blend = field_blend_linear};
    return color;
}

template <typename Record>
auto drawn(const Image& image, const std::string& name, const Record& record, id<MTLBuffer> shapes, std::uint32_t rows, std::vector<id<MTLAllocation>> reached) -> Sheet {
    const auto target = [&](MTLPixelFormat format) { return checked(image.gpu.texture(image.extent, format, MTLTextureUsageRenderTarget)); };
    const id<MTLTexture> colors = target(MTLPixelFormatRGBA32Float);
    const id<MTLTexture> named = target(MTLPixelFormatR32Uint);
    const id<MTLBuffer> places = checked(image.gpu.upload(std::views::indices(rows) | std::ranges::to<std::vector>()));
    const std::vector<test::metal::Buffer_binding> bound{{.index = 0, .buffer = image.uniform(record)}, {.index = 1, .buffer = shapes}, {.index = 3, .buffer = places}};
    const auto read = [&](std::size_t most) { return std::vector<test::metal::Buffer_binding>(std::from_range, bound | std::views::take(shapes != nil ? most : 1U)); };
    constexpr test::metal::Blend_equation over{.destination = MTLBlendFactorOneMinusSourceAlpha};
    const std::array<Step, 1> steps{test::metal::Render_pass{
        .colors = {{.texture = colors}, {.texture = named}},
        .draws = {
            {.vertex_entry = name + "_vertex",
                .fragment_entry = name + "_fragment",
                .vertex_buffers = read(3),
                .fragment_buffers = read(2),
                .targets = {{.blending = test::metal::Blending{.rgb = over, .alpha = over}}, {}},
                .primitive = MTLPrimitiveTypeTriangleStrip,
                .vertex_count = 4,
                .instance_count = rows,
                .indirect_resources = std::move(reached),
                .constants = {{.index = chart_constant_identified, .value = true}}}
        }
    }};
    return {.colors = image.read(colors, steps), .rows = checked(image.gpu.read_texture<std::uint32_t>(named))};
}

auto marked(const Image& image, const std::vector<std::array<float, 2>>& places, float radius, chart_shape shape) -> Sheet {
    const id<MTLBuffer> numbers = checked(image.gpu.upload(places));
    const id<MTLBuffer> knots = image.uniform(white);
    const chart_mark_columns rows{
        .across = column(numbers, 0, 2),
        .up = column(numbers, 1, 2),
        .shape = constant(0),
        .radius = channel(constant(radius)),
        .turn = channel(constant(0)),
        .color = painted(knots),
        .opacity = channel(constant(1))
    };
    return drawn(image,
        "chart_marks",
        chart_marks{.frame = even(), .page = page(), .rows = rows, .earlier = rows, .progress = 1, .shapes = 1},
        image.uniform(shape),
        static_cast<std::uint32_t>(places.size()),
        {numbers, knots});
}

auto grown(const Image& image, float progress) -> Sheet {
    const id<MTLBuffer> numbers = checked(image.gpu.upload(std::to_array<std::array<float, 2>>({{16.5F, 16.5F}, {48.5F, 48.5F}})));
    const id<MTLBuffer> knots = image.uniform(white);
    const auto state = [&](std::uint32_t count) {
        const auto limited = [&](chart_column held) {
            held.count = count;
            return held;
        };
        return chart_mark_columns{
            .across = limited(column(numbers, 0, 2)),
            .up = limited(column(numbers, 1, 2)),
            .shape = constant(0),
            .radius = channel(constant(4)),
            .turn = channel(constant(0)),
            .color = painted(knots),
            .opacity = channel(constant(1))
        };
    };
    return drawn(image,
        "chart_marks",
        chart_marks{.frame = even(), .page = page(), .rows = state(2), .earlier = state(1), .progress = progress, .shapes = 1},
        image.uniform(chart_shape{.aspect = 1}),
        2,
        {numbers, knots});
}

auto barred(const Image& image, chart_frame frame, std::array<float, 4> interval, chart_edge edge) -> Sheet {
    const id<MTLBuffer> knots = image.uniform(white);
    const chart_bar_columns rows{
        .across_low = constant(interval[0]),
        .across_high = constant(interval[1]),
        .up_low = constant(interval[2]),
        .up_high = constant(interval[3]),
        .color = painted(knots),
        .opacity = channel(constant(1))
    };
    return drawn(image, "chart_bars", chart_bars{.frame = frame, .page = page(), .rows = rows, .earlier = rows, .edge = edge, .progress = 1}, nil, 1, {knots});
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
    with_image(side, side, [=](const Image& image) {
        const auto sheet = marked(image, {{20.3F, 31.8F}}, radius, shape);
        CHECK_THAT(sheet.ink(), Catch::Matchers::WithinRel(std::numbers::pi * radius * radius, 0.08));
    });
}

TEST_CASE("A row the earlier state of a chart lacks fades in", "[gpu]") {
    with_image(side, side, [](const Image& image) static {
        const auto sheet = grown(image, 0.25F);
        const auto at = [&](std::size_t x, std::size_t y) { return sheet.colors[(y * side) + x][3]; };
        CHECK_THAT(at(16, 16), Catch::Matchers::WithinAbs(1, 1e-3));
        CHECK_THAT(at(48, 48), Catch::Matchers::WithinAbs(0.25, 1e-3));
    });
}

TEST_CASE("A bar in a round frame covers its share of the ring between its two radii", "[gpu]") {
    const auto [start, share] = GENERATE(table<float, float>({{0.0F, 0.25F}, {0.3F, 0.6F}, {0.0F, 1.0F}}));
    CAPTURE(start, share);
    with_image(side, side, [=](const Image& image) {
        const chart_frame dial{
            .across = value_scale_between(0, 1),
            .up = value_scale_between(0, 1),
            .origin = {side / 2.0F, side / 2.0F},
            .extent = {12, 28},
            .start = -1,
            .sweep = 2 * std::numbers::pi_v<float>,
            .layout = chart_layout_round
        };
        const auto sheet = barred(image, dial, {start, start + share, 0, 1}, {});
        CHECK_THAT(sheet.ink(), Catch::Matchers::WithinRel(std::numbers::pi * ((28.0 * 28.0) - (12.0 * 12.0)) * share, 0.01));
    });
}

TEST_CASE("A bar of no length draws a line as thin as asked", "[gpu]") {
    with_image(side, side, [](const Image& image) static {
        const auto sheet = barred(image, even(), {10, 50, 20.5F, 20.5F}, {.least = {0, 1}});
        CHECK_THAT(sheet.ink(), Catch::Matchers::WithinRel(40.0, 0.01));
    });
}

TEST_CASE("Only marks in view are listed, in the order of their rows", "[gpu]") {
    with_image(side, side, [](const Image& image) static {
        const id<MTLBuffer> numbers = checked(image.gpu.upload(std::to_array<std::array<float, 2>>({{32, 32}, {-20, 32}, {-3, 32}, {32, 90}, {60, 60}})));
        const id<MTLBuffer> knots = image.uniform(white);
        const chart_mark_columns rows{
            .across = column(numbers, 0, 2),
            .up = column(numbers, 1, 2),
            .shape = constant(0),
            .radius = channel(constant(5)),
            .turn = channel(constant(0)),
            .color = painted(knots),
            .opacity = channel(constant(1))
        };
        const id<MTLBuffer> seen = checked(image.gpu.buffer(5 * sizeof(std::uint32_t)));
        const std::array<Step, 1> steps{test::metal::Dispatch{
            .entry = "chart_marks_seen",
            .grid = MTLSizeMake(5, 1, 1),
            .buffers =
                {{.index = 0, .buffer = seen},
                    {.index = 1, .buffer = checked(image.gpu.buffer(sizeof(chart_bin)))},
                    {.index = 2, .buffer = image.uniform(chart_marks{.frame = even(), .page = page(), .rows = rows, .earlier = rows, .progress = 1, .shapes = 1, .count = 5})},
                    {.index = 3, .buffer = image.uniform(chart_shape{.aspect = 1})}},
            .indirect_resources = {numbers, knots}
        }};
        checked(image.gpu.run(steps));
        CHECK(checked(image.gpu.read<std::uint32_t>(seen)) == std::vector<std::uint32_t>{1, 0, 1, 0, 1});
    });
}

TEST_CASE("A pointer finds the row of the mark on top", "[gpu]") {
    with_image(side, side, [](const Image& image) static {
        const auto sheet = marked(image, {{20.5F, 20.5F}, {28.5F, 20.5F}}, 6, {.aspect = 1});
        const auto at = [&](std::size_t x, std::size_t y) { return sheet.rows[(y * side) + x]; };
        CHECK(at(20, 20) == 1U);
        CHECK(at(24, 20) == 2U);
        CHECK(at(32, 20) == 2U);
        CHECK(at(40, 20) == 0U);
    });
}

}
