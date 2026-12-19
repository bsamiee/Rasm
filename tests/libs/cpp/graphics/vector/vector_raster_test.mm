#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <iterator>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>
#include <vector>

#include "catch2/tolerance.hpp"
#include "metal/compute_harness.hpp"

extern "C" {
#include "graphics/shading/primitives.h"
#include "graphics/vector/vector.h"
}

namespace {

using test::metal::Buffer_binding;
using test::metal::checked;
using test::metal::Compute_harness;
using test::metal::Dispatch;
using test::metal::Render_attachment;
using test::metal::Render_draw;
using test::metal::Render_pass;
using test::metal::rgba32f_pass;
using test::metal::Step;

// --- [TYPES] ---------------------------------------------------------------------------

enum class Pipeline : std::uint8_t { compute, render };

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr double half_tolerance = 0.0005;

// --- [OPERATIONS] ----------------------------------------------------------------------

inline constexpr auto pack_point16 = [](const simd_float2 point, const simd_float4 bounds, bool curve) {
    const auto quantize = [](float coordinate, float origin, float extent) {
        return extent > 0.0F ? static_cast<std::uint32_t>(std::lround(std::clamp((coordinate - origin) / extent, 0.0F, 1.0F) * 32767.0F)) : 0U;
    };
    return quantize(point.x, bounds.x, bounds.z) | (curve ? 0x8000U : 0U) | (quantize(point.y, bounds.y, bounds.w) << 16U);
};

inline constexpr auto pack_chain = [](std::span<const simd_float2> points, simd_float4 bounds) {
    return std::views::indices((points.size() - 1UZ) / 2UZ)
           | std::views::transform([=](std::size_t quad) {
                 return std::array{pack_point16(points[2UZ * quad], bounds, false), pack_point16(points[(2UZ * quad) + 1UZ], bounds, true), pack_point16(points[(2UZ * quad) + 2UZ], bounds, false)};
             })
           | std::views::join
           | std::ranges::to<std::vector>();
};

inline constexpr auto tile_count_of = [](vector_tile_uniforms uniforms) static {
    const simd_uint2 grid = vector_tile_grid(uniforms);
    return std::size_t{grid.x} * std::size_t{grid.y};
};

inline constexpr auto tile_pass = [](const Compute_harness& harness, const vector_tile_uniforms uniforms, std::span<const vector_primitive> primitives, std::span<const std::uint32_t> initial) {
    const simd_uint2 grid = vector_tile_grid(uniforms);
    const auto ranges = primitives
                        | std::views::transform([uniforms](const vector_primitive& primitive) { return vector_tiles_covered(primitive.bounds, primitive.stroke_width, uniforms); })
                        | std::ranges::to<std::vector>();
    return Dispatch{
        .entry = "vector_tile_bins",
        .grid = MTLSizeMake(grid.x, grid.y, 1),
        .buffers =
            {{.index = 0, .buffer = checked(harness.upload(std::array{uniforms}))},
                {.index = 1, .buffer = checked(harness.upload(ranges))},
                {.index = 2, .buffer = checked(harness.upload(std::vector<vector_tile_bin>(tile_count_of(uniforms), {.offset = UINT32_MAX, .count = UINT32_MAX})))},
                {.index = 3, .buffer = checked(harness.upload(initial))}},
        .simd_rows = true
    };
};

inline constexpr auto resolve = [](const Pipeline pipeline,
                                    const vector_tile_uniforms uniforms,
                                    std::span<const vector_primitive> primitives,
                                    std::span<const std::uint32_t> points,
                                    std::span<const vector_clip_span> clip_spans = {},
                                    std::span<const vector_clip> clips = {}) -> std::vector<std::array<float, 4>> {
    @autoreleasepool {
        const auto harness = checked(Compute_harness::open(TEST_METALLIB));
        const std::vector<vector_clip_span> unclipped(primitives.size());
        const std::array unread{vector_clip{}};
        const auto bound = [&harness](NSUInteger index, const auto& values) { return Buffer_binding{.index = index, .buffer = checked(harness.upload(values))}; };
        const std::array scene{
            bound(0U, std::array{uniforms}),
            bound(1U, primitives),
            bound(2U, points),
            bound(5U, clip_spans.empty() ? std::span<const vector_clip_span>{unclipped} : clip_spans),
            bound(6U, clips.empty() ? std::span<const vector_clip>{unread} : clips)
        };
        const MTLSize extent = MTLSizeMake(uniforms.viewport_width, uniforms.viewport_height, 1);
        switch (pipeline) {
        case Pipeline::compute: {
            auto tiles = tile_pass(harness, uniforms, primitives, std::vector<std::uint32_t>(tile_count_of(uniforms) * primitives.size()));
            auto resolve_tiles = Dispatch{
                .entry = "vector_resolve_compute",
                .grid = extent,
                .buffers = {scene[0], scene[1], scene[2], {.index = 3, .buffer = tiles.buffers[2].buffer}, {.index = 4, .buffer = tiles.buffers[3].buffer}, scene[3], scene[4]}
            };
            std::vector<Step> commands;
            commands.reserve(2);
            commands.emplace_back(std::move(tiles));
            return rgba32f_pass(harness, std::move(resolve_tiles), std::move(commands));
        }
        case Pipeline::render: {
            const auto target = checked(harness.texture(extent, MTLPixelFormatRGBA16Float, MTLTextureUsageRenderTarget));
            const simd_float4 clear = uniforms.background_color;
            const std::array steps{Step{Render_pass{
                .label = "vector_render",
                .colors = {Render_attachment{
                    .texture = target,
                    .clear = MTLClearColorMake(static_cast<double>(clear.x * clear.w), static_cast<double>(clear.y * clear.w), static_cast<double>(clear.z * clear.w), static_cast<double>(clear.w))
                }},
                .draws = {Render_draw{
                    .vertex_entry = "vector_quad_vertex",
                    .fragment_entry = "vector_resolve_fragment",
                    .vertex_buffers = {scene[0], scene[1]},
                    .fragment_buffers = {scene[1], scene[2], scene[3], scene[4]},
                    .primitive = MTLPrimitiveTypeTriangleStrip,
                    .vertex_count = 4U,
                    .instance_count = primitives.size()
                }}
            }}};
            return checked(harness.run(steps).and_then([&](const auto&) { return harness.read_texture<std::array<_Float16, 4>>(target); }))
                   | std::views::transform([](const std::array<_Float16, 4>& texel) static { return std::apply([](auto... channel) { return std::array{static_cast<float>(channel)...}; }, texel); })
                   | std::ranges::to<std::vector>();
        }
        }
        std::unreachable();
    }
};

inline constexpr auto filled = [](simd_float4 bounds, std::size_t quads, vector_fill_rule rule, float stroke = 0.0F) static {
    return vector_primitive{
        .bounds = bounds,
        .fill_color = {1, 0, 0, 0.5F},
        .stroke_color = {0, 1, 0, 0.5F},
        .point_offset = 0,
        .quad_count = static_cast<std::uint32_t>(quads),
        .stroke_width = stroke,
        .fill_rule = rule,
        .blend_mode = blending_mode_code_normal,
        .fill_image = {},
        .stroke_image = {}
    };
};

constexpr auto rectangle = [](simd_float4 bounds) {
    const simd_float2 lo{bounds.x, bounds.y};
    const simd_float2 hi{bounds.x + bounds.z, bounds.y + bounds.w};
    const std::array<simd_float2, 9> path{
        {lo, {0.5F * (lo.x + hi.x), lo.y}, {hi.x, lo.y}, {hi.x, 0.5F * (lo.y + hi.y)}, hi, {0.5F * (lo.x + hi.x), hi.y}, {lo.x, hi.y}, {lo.x, 0.5F * (lo.y + hi.y)}, lo}
    };
    return pack_chain(path, bounds);
};

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Tile bins preserve painter order and exact compact extents across threadgroups", "[gpu][vector]") {
    @autoreleasepool {
        const auto harness = checked(Compute_harness::open(TEST_METALLIB));
        constexpr std::uint32_t tile_size = 8;
        const auto count = GENERATE(31U, 32U, 33U, 65U);
        const auto uniforms = vector_tile_uniforms{.background_color = {}, .viewport_width = 45, .viewport_height = 29, .tile_size = tile_size, .primitive_count = count};
        constexpr std::uint32_t columns = 6;
        constexpr std::uint32_t rows = 4;
        const auto primitives = std::views::indices(count) | std::views::transform([](std::uint32_t primitive) {
            const float x = static_cast<float>(primitive * 13 % 64) - 10;
            const float y = static_cast<float>(primitive * 7 % 40) - 5;
            return filled(simd_float4{x, y, 6, 4}, 0, vector_fill_rule_non_zero, static_cast<float>(primitive % 3) * 2);
        }) | std::ranges::to<std::vector>();
        const auto members = std::views::indices(columns * rows) | std::views::transform([&](std::uint32_t tile) {
            const auto row = tile / columns;
            const float x = static_cast<float>((tile % columns) * tile_size) + 4;
            const float y = static_cast<float>(row * tile_size) + 4;
            return std::views::indices(count) | std::views::filter([&](std::uint32_t primitive) {
                const auto& item = primitives[primitive];
                const float expansion = 2 + item.stroke_width / 2;
                return std::abs(x - (item.bounds.x + 3)) <= 7 + expansion && std::abs(y - (item.bounds.y + 2)) <= 6 + expansion;
            }) | std::ranges::to<std::vector>();
        }) | std::ranges::to<std::vector>();
        const auto expected = std::views::concat(members | std::views::join, std::views::single(UINT32_MAX)) | std::ranges::to<std::vector>();
        const std::vector<std::uint32_t> initial(expected.size(), UINT32_MAX);
        auto pass = tile_pass(harness, uniforms, primitives, initial);
        const auto bins_buffer = pass.buffers[2].buffer;
        const auto members_buffer = pass.buffers[3].buffer;
        const auto bins = checked(harness.run(std::array{Step{std::move(pass)}}).and_then([&](const auto&) { return harness.read<vector_tile_bin>(bins_buffer); }));
        REQUIRE(bins.size() == members.size());
        std::ranges::for_each(std::views::indices(bins.size()), [&](std::size_t index) {
            CAPTURE(count, index);
            CHECK(bins[index].offset == static_cast<std::size_t>(std::ranges::distance(std::span{members}.first(index) | std::views::join)));
            CHECK(bins[index].count == members[index].size());
        });
        CHECK_THAT(checked(harness.read<std::uint32_t>(members_buffer)), Catch::Matchers::RangeEquals(expected));
    }
}

TEST_CASE("A stroke covers its intersection with a pixel and lies above the translucent fill", "[gpu][vector]") {
    const auto pipeline = GENERATE(Pipeline::compute, Pipeline::render);
    const float width = GENERATE(0.25F, 0.5F, 1.0F, 2.0F, 3.0F);
    const float edge = GENERATE(2.0F, 2.25F, 2.5F);
    const simd_float4 bounds{edge, 0, 8, 8};
    const auto shape = filled(bounds, 4, vector_fill_rule_non_zero, width);
    const vector_tile_uniforms uniforms{.background_color = {0, 0, 1, 0.25F}, .viewport_width = 13, .viewport_height = 8, .tile_size = 4, .primitive_count = 1};
    const auto pixels = resolve(pipeline, uniforms, std::array{shape}, rectangle(bounds));
    std::ranges::for_each(std::views::indices(6UZ), [&](std::size_t col) {
        CAPTURE(pipeline, width, edge, col);
        const auto left = static_cast<float>(col);
        const auto right = left + 1;
        const float green = 0.5F * std::max(0.0F, std::min(right, edge + width / 2) - std::max(left, edge - width / 2));
        const float shared = std::max(0.0F, std::min(right, edge + width / 2) - std::max(left, edge));
        const float red = 0.5F * std::clamp(right - edge, 0.0F, 1.0F) - 0.25F * shared;
        const float blue = (1 - green - red) / 4;
        CHECK_THAT(pixels[(3UZ * uniforms.viewport_width) + col], Catch::Matchers::RangeEquals(std::array{red, green, blue, red + green + blue}, test::Tolerance{half_tolerance}));
    });
}

TEST_CASE("Painter order decides which color covers the overlap while multiply affects only the intersection", "[gpu][vector]") {
    const auto pipeline = GENERATE(Pipeline::compute, Pipeline::render);
    const auto mode = GENERATE(blending_mode_code_multiply, blending_mode_code_normal);
    const auto reverse = GENERATE(false, true);
    constexpr simd_float4 bounds{0, 0, 8, 8};
    const auto layer = [=](bool green) {
        return vector_primitive{
            .bounds = bounds,
            .fill_color = green ? simd_float4{0, 1, 0, 0.25F} : simd_float4{1, 0, 0, 0.5F},
            .stroke_color = {},
            .point_offset = 0,
            .quad_count = 4,
            .stroke_width = 0,
            .fill_rule = vector_fill_rule_non_zero,
            .blend_mode = static_cast<std::uint16_t>(mode),
            .fill_image = {},
            .stroke_image = {}
        };
    };
    const vector_tile_uniforms uniforms{.background_color = {}, .viewport_width = 8, .viewport_height = 8, .tile_size = 4, .primitive_count = 2};
    const auto actual = resolve(pipeline, uniforms, std::array{layer(reverse), layer(!reverse)}, rectangle(bounds));
    const auto overlap = mode == blending_mode_code_normal ? 0.5F * 0.25F : 0.0F;
    const float red = 0.5F * 0.75F + (reverse ? overlap : 0.0F);
    const float green = 0.25F * 0.5F + (reverse ? 0.0F : overlap);
    const std::array expected{red, green, 0.0F, 1 - 0.5F * 0.75F};
    CAPTURE(pipeline, mode, reverse);
    CHECK_THAT(actual, Catch::Matchers::RangeEquals(std::views::repeat(expected, 64)));
}

TEST_CASE("A tile bin holding every primitive of the scene composites each layer in painter order", "[gpu][vector]") {
    constexpr std::uint32_t side = 8;
    constexpr std::uint32_t layers = 1U << 16U;
    constexpr simd_float4 bounds{0, 0, side, side};
    const auto primitives = std::views::indices(layers) | std::views::transform([&](std::uint32_t layer) {
        auto primitive = filled(bounds, 4, vector_fill_rule_non_zero);
        primitive.fill_color = layer % 2U == 0U ? simd_float4{1, 0, 0, 0.5F} : simd_float4{0, 1, 0, 0.5F};
        return primitive;
    }) | std::ranges::to<std::vector>();
    const vector_tile_uniforms uniforms{.background_color = {0, 0, 1, 1}, .viewport_width = side, .viewport_height = side, .tile_size = side, .primitive_count = layers};
    const auto pixels = resolve(Pipeline::compute, uniforms, primitives, rectangle(bounds));
    const std::array<float, 4> settled{1.0F / 3.0F, 2.0F / 3.0F, 0.0F, 1.0F};
    CHECK_THAT(pixels | std::views::join, Catch::Matchers::RangeEquals(std::views::repeat(settled, side * side) | std::views::join, test::Tolerance{0.002}));
}

TEST_CASE("A doubled loop cancels only under even-odd fill and leaves a disconnected contour intact", "[gpu][vector]") {
    const auto pipeline = GENERATE(Pipeline::compute, Pipeline::render);
    const auto rule = GENERATE(vector_fill_rule_non_zero, vector_fill_rule_even_odd);
    CAPTURE(pipeline, rule);
    constexpr std::uint32_t width = 13;
    constexpr std::uint32_t height = 5;
    const std::array<simd_float2, 9> first{{{1, 1}, {3, 1}, {5, 1}, {5, 2.5F}, {5, 4}, {3, 4}, {1, 4}, {1, 2.5F}, {1, 1}}};
    const std::array<simd_float2, 11> second{{{7, 0}, {9, 0}, {11, 0}, {11, 1.5F}, {11, 3}, {9, 3}, {7, 3}, {7, 1.5F}, {7, 0}, {7.00001F, 0.00001F}, {7, 0}}};
    const simd_float4 bounds{1, 0, 10, 4};
    const auto loop = pack_chain(first, bounds);
    const auto points = std::views::concat(loop, loop, pack_chain(second, bounds)) | std::ranges::to<std::vector>();
    const vector_tile_uniforms uniforms{.background_color = {0, 0, 1, 0.25F}, .viewport_width = width, .viewport_height = height, .tile_size = 4, .primitive_count = 1};
    const auto pixels = resolve(pipeline, uniforms, std::array{filled(bounds, points.size() / 3U, rule)}, points);
    const auto expected = std::views::indices(width * height) | std::views::transform([=](std::uint32_t index) {
        const auto col = index % width;
        const auto row = index / width;
        const bool repeated = rule == vector_fill_rule_non_zero && col >= 1U && col < 5U && row >= 1U && row < 4U;
        const bool disconnected = col >= 7U && col < 11U && row < 3U;
        const float alpha = repeated || disconnected ? 0.5F : 0.0F;
        const float blue = (1 - alpha) / 4;
        return std::array{alpha, 0.0F, blue, alpha + blue};
    }) | std::ranges::to<std::vector>();
    CHECK_THAT(pixels | std::views::join, Catch::Matchers::RangeEquals(expected | std::views::join, test::Tolerance{half_tolerance}));
}

TEST_CASE("Two quadratic arcs fill the lens between their parabolas", "[gpu][vector]") {
    const auto pipeline = GENERATE(Pipeline::compute, Pipeline::render);
    constexpr std::uint32_t width = 16;
    constexpr std::uint32_t height = 16;
    const std::array<simd_float2, 5> points{{{2.0F, 8.0F}, {8.0F, -2.0F}, {14.0F, 8.0F}, {8.0F, 18.0F}, {2.0F, 8.0F}}};
    const auto primitive = filled(simd_float4{2.0F, -2.0F, 12.0F, 20.0F}, (points.size() - 1U) / 2U, vector_fill_rule_non_zero);
    const vector_tile_uniforms uniforms{.background_color = {0, 0, 1, 0.25F}, .viewport_width = width, .viewport_height = height, .tile_size = 8, .primitive_count = 1};
    const auto pixels = resolve(pipeline, uniforms, std::array{primitive}, pack_chain(points, primitive.bounds));
    const auto height_at = [](double x) { return 5.0 * (1 - std::pow((x - 8) / 6, 2)); };
    std::ranges::for_each(std::views::indices(width * height), [&](std::uint32_t pixel) {
        const auto x = static_cast<double>(pixel % width);
        const std::uint32_t row = pixel / width;
        const auto y = static_cast<double>(row);
        const auto low = std::min(height_at(x), height_at(x + 1));
        const auto high = std::max(height_at(x), height_at(x + 1));
        const auto offset = std::abs(y + 0.5 - 8);
        const double least = offset + 0.5 < low ? 0.5 - half_tolerance : 0.0;
        const double most = offset - 0.5 > high ? half_tolerance : 0.5;
        const float alpha = pixels[pixel][0];
        CAPTURE(pipeline, x, y);
        CHECK((static_cast<double>(alpha) >= least && static_cast<double>(alpha) <= most));
        CHECK_THAT(pixels[pixel][2] + alpha / 4, Catch::Matchers::WithinAbs(0.25, half_tolerance));
    });
}

TEST_CASE("Nested clips mask the composed fill and stroke over their shared pixel area", "[gpu][vector]") {
    const auto pipeline = GENERATE(Pipeline::compute, Pipeline::render);
    constexpr std::uint32_t width = 12;
    constexpr std::uint32_t height = 8;
    const simd_float4 shape{0, 0, width, height};
    const simd_float4 clip_x{2.25F, 0, 6, height};
    const simd_float4 clip_y{0, 1.25F, width, 4};
    const auto points = std::array{rectangle(shape), rectangle(clip_x), rectangle(clip_y)} | std::views::join | std::ranges::to<std::vector>();
    const auto opacity = GENERATE(0.0F, 0.375F, 1.0F);
    const auto stroke = GENERATE(0.0F, 4.0F);
    const std::array clips{
        vector_clip{.bounds = clip_x, .point_offset = 12, .quad_count = 4, .opacity = opacity, .fill_rule = vector_fill_rule_non_zero},
        vector_clip{.bounds = clip_y, .point_offset = 24, .quad_count = 4, .opacity = 0.5F, .fill_rule = vector_fill_rule_even_odd}
    };
    const std::array clip_spans{vector_clip_span{.offset = 0, .count = 2}};
    const vector_tile_uniforms uniforms{.background_color = {0, 0, 1, 0.25F}, .viewport_width = width, .viewport_height = height, .tile_size = 4, .primitive_count = 1};
    const auto pixels = resolve(pipeline, uniforms, std::array{filled(shape, 4, vector_fill_rule_non_zero, stroke)}, points, clip_spans, clips);
    const auto expected = std::views::indices(std::size_t(width) * height) | std::views::transform([=](std::size_t index) {
        const auto area = [](float start, float length, float pixel) { return std::max(0.0F, std::min(pixel + 1, start + length) - std::max(pixel, start)); };
        const float coverage_x = area(clip_x.x, clip_x.z, static_cast<float>(index % width));
        const auto row = index / width;
        const float coverage_y = area(clip_y.y, clip_y.w, static_cast<float>(row));
        const float clip = 0.5F * opacity * coverage_x * coverage_y;
        const float stroke_alpha = static_cast<float>(row) < 0.5F * stroke ? 0.5F : 0.0F;
        const float red = clip * 0.5F * (1.0F - stroke_alpha);
        const float green = clip * stroke_alpha;
        const float blue = 0.25F * (1.0F - red - green);
        return std::array{red, green, blue, red + green + blue};
    }) | std::ranges::to<std::vector>();
    CAPTURE(pipeline, opacity, stroke);
    CHECK_THAT(pixels | std::views::join, Catch::Matchers::RangeEquals(expected | std::views::join, test::Tolerance{half_tolerance}));
}

TEST_CASE("Coincident path and clip edges preserve shared area and exclude opposite interiors", "[gpu][vector]") {
    const auto pipeline = GENERATE(Pipeline::compute, Pipeline::render);
    const bool same = GENERATE(false, true);
    constexpr simd_float4 bounds{2.375F, 0, 6, 8};
    const simd_float4 mask = same ? bounds : simd_float4{0, 0, bounds.x, 8};
    const auto points = std::array{rectangle(bounds), rectangle(mask)} | std::views::join | std::ranges::to<std::vector>();
    const std::array clips{vector_clip{.bounds = mask, .point_offset = 12, .quad_count = 4, .opacity = 1, .fill_rule = vector_fill_rule_non_zero}};
    const std::array spans{vector_clip_span{.offset = 0, .count = 1}};
    const vector_tile_uniforms uniforms{.background_color = {}, .viewport_width = 10, .viewport_height = 8, .tile_size = 4, .primitive_count = 1};
    const auto pixels = resolve(pipeline, uniforms, std::array{filled(bounds, 4, vector_fill_rule_non_zero, 0.125F)}, points, spans, clips);
    const float green = 0.5F * 0.0625F;
    const float red = same ? 0.5F * (0.625F - green) : 0.0F;
    CHECK_THAT(pixels[3UZ * uniforms.viewport_width + 2], Catch::Matchers::RangeEquals(std::array{red, green, 0.0F, red + green}, test::Tolerance{half_tolerance}));
}

TEST_CASE("Dissolve paints each pixel wholly with its ink or leaves the backdrop, marking pixels at the ink's opacity", "[gpu][vector]") {
    const auto pipeline = GENERATE(Pipeline::compute, Pipeline::render);
    CAPTURE(pipeline);
    constexpr std::uint32_t side = 64;
    constexpr simd_float4 bounds{0, 0, side, side};
    const vector_primitive primitive{
        .bounds = bounds,
        .fill_color = {1, 0, 0, 0.25F},
        .stroke_color = {},
        .point_offset = 0,
        .quad_count = 4,
        .stroke_width = 0,
        .fill_rule = vector_fill_rule_non_zero,
        .blend_mode = blending_mode_code_dissolve,
        .fill_image = {},
        .stroke_image = {}
    };
    const vector_tile_uniforms uniforms{.background_color = {0, 0, 1, 1}, .viewport_width = side, .viewport_height = side, .tile_size = 16, .primitive_count = 1};
    const auto pixels = resolve(pipeline, uniforms, std::array{primitive}, rectangle(bounds));
    constexpr std::array<float, 4> ink{1, 0, 0, 1};
    constexpr std::array<float, 4> backdrop{0, 0, 1, 1};
    const auto marked = std::ranges::count_if(pixels, [&ink](const std::array<float, 4>& pixel) { return std::ranges::equal(pixel, ink); });
    const auto kept = std::ranges::count_if(pixels, [&backdrop](const std::array<float, 4>& pixel) { return std::ranges::equal(pixel, backdrop); });
    CHECK(marked + kept == std::ssize(pixels));
    CHECK((marked >= 886 && marked <= 1162));
}

}
