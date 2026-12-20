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
#include <iterator>
#include <limits>
#include <numeric>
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
using test::metal::Render_pass;
using test::metal::rgba32f_pass;
using test::metal::Step;

// --- [TYPES] ---------------------------------------------------------------------------

enum class Pipeline : std::uint8_t { compute, render };

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr double half_tolerance = 0.0005;

// --- [MODELS] --------------------------------------------------------------------------

struct Binning {
    MTLSize grid{};
    id<MTLBuffer> ranges;
    id<MTLBuffer> bins;
    id<MTLBuffer> indices;

    auto gather(id<MTLBuffer> uniforms) const -> Dispatch {
        return {
            .entry = "vector_tile_bins",
            .grid = grid,
            .buffers = {{.index = 0U, .buffer = uniforms}, {.index = 1U, .buffer = ranges}, {.index = 2U, .buffer = bins}, {.index = 3U, .buffer = indices}},
            .simd_rows = true
        };
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto pack_chain = [](std::span<const simd_float2> points, simd_float4 bounds) static {
    const auto quantize = [](float coordinate, float origin, float extent) static {
        constexpr auto maximum = static_cast<float>(std::numeric_limits<std::int16_t>::max());
        return extent > 0.0F ? static_cast<std::uint32_t>(std::lround(std::clamp((coordinate - origin) / extent, 0.0F, 1.0F) * maximum)) : 0U;
    };
    constexpr std::uint32_t lane = std::numeric_limits<std::uint16_t>::digits;
    constexpr std::uint32_t curve = 1U << std::uint32_t{std::numeric_limits<std::int16_t>::digits};
    const auto pack = [&](simd_float2 point) { return quantize(point.x, bounds.x, bounds.z) | (quantize(point.y, bounds.y, bounds.w) << lane); };
    const auto quadratic = [&](simd_float2 start, simd_float2 control, simd_float2 end) {
        return std::array{pack(start), pack(control) | curve, pack(end)};
    };
    return points | std::views::adjacent_transform<3>(quadratic) | std::views::stride(2) | std::views::join | std::ranges::to<std::vector>();
};

constexpr auto bound = [](const Compute_harness& harness, NSUInteger index, const auto& values) static { return Buffer_binding{.index = index, .buffer = checked(harness.upload(values))}; };

auto prepare_bins(const Compute_harness& harness, vector_tile_uniforms uniforms, std::span<const vector_primitive> primitives) -> Binning {
    const simd_uint2 grid = vector_tile_grid(uniforms);
    const auto ranges = primitives
                        | std::views::transform([uniforms](const vector_primitive& primitive) { return vector_tiles_covered(primitive.bounds, primitive.stroke_width, uniforms); })
                        | std::ranges::to<std::vector>();
    const auto area = [](const vector_tile_range& range) static { return std::size_t{range.extent.x} * range.extent.y; };
    const auto references = std::ranges::fold_left(ranges | std::views::transform(area), 0UZ, std::plus{});
    return {
        .grid = MTLSizeMake(grid.x, grid.y, 1),
        .ranges = checked(harness.upload(ranges)),
        .bins = checked(harness.upload(std::vector<vector_tile_bin>(std::size_t{grid.x} * grid.y, {.offset = UINT32_MAX, .count = UINT32_MAX}))),
        .indices = checked(harness.upload(std::vector(references + 1UZ, UINT32_MAX)))
    };
}

constexpr auto filled = [](simd_float4 bounds,
                            float stroke = 0.0F,
                            simd_float4 color = {1, 0, 0, 0.5F},
                            Blending_mode_code mode = blending_mode_code_normal,
                            std::size_t quads = 4,
                            vector_fill_rule rule = vector_fill_rule_non_zero) static {
    return vector_primitive{
        .bounds = bounds,
        .fill_color = color,
        .stroke_color = {0, 1, 0, 0.5F},
        .point_offset = 0,
        .quad_count = static_cast<std::uint32_t>(quads),
        .stroke_width = stroke,
        .fill_rule = rule,
        .blend_mode = static_cast<std::uint16_t>(mode),
        .fill_image = {},
        .stroke_image = {}
    };
};

constexpr auto corners = [](simd_float4 bounds) static {
    const simd_float2 low = bounds.xy;
    const simd_float2 high = low + bounds.zw;
    const simd_float2 mid = (low + high) / 2.0F;
    return std::array<simd_float2, 9>{{low, {mid.x, low.y}, {high.x, low.y}, {high.x, mid.y}, high, {mid.x, high.y}, {low.x, high.y}, {low.x, mid.y}, low}};
};

constexpr auto rectangle = [](simd_float4 bounds) static { return pack_chain(corners(bounds), bounds); };

constexpr auto coverage = [](float pixel, float start, float end) static { return std::max(0.0F, std::min(pixel + 1, end) - std::max(pixel, start)); };

constexpr auto over_blue = [](float red, float green = 0.0F) static {
    const float blue = (1 - red - green) / 4;
    return std::array{red, green, blue, red + green + blue};
};

// --- [SERVICES] ------------------------------------------------------------------------

struct Raster {
    simd_uint2 viewport{};
    std::uint32_t tile_size = 4;
    simd_float4 background{0, 0, 1, 0.25F};

    auto uniforms(std::size_t count) const -> vector_tile_uniforms {
        return {.background_color = background, .viewport_width = viewport.x, .viewport_height = viewport.y, .tile_size = tile_size, .primitive_count = static_cast<std::uint32_t>(count)};
    }

    auto resolve(Pipeline pipeline, std::span<const vector_primitive> primitives, std::span<const std::uint32_t> points, std::span<const vector_clip> clips = {}) const
        -> std::vector<std::array<float, 4>> {
        @autoreleasepool {
            const auto harness = checked(Compute_harness::open(TEST_METALLIB));
            const auto settings = uniforms(primitives.size());
            const auto extent = MTLSizeMake(viewport.x, viewport.y, 1);
            const auto uniform = bound(harness, 0U, std::views::single(settings));
            const auto shapes = bound(harness, 1U, primitives);
            const auto curves = bound(harness, 2U, points);
            const auto spans = bound(harness, 5U, std::vector<vector_clip_span>(primitives.size(), {.offset = 0, .count = static_cast<std::uint32_t>(clips.size())}));
            const auto masks = clips.empty() ? bound(harness, 6U, std::views::single(vector_clip{})) : bound(harness, 6U, clips);
            const auto compute = [&] {
                const auto tiles = prepare_bins(harness, settings, primitives);
                auto pass = Dispatch{
                    .entry = "vector_resolve_compute", .grid = extent, .buffers = {uniform, shapes, curves, {.index = 3, .buffer = tiles.bins}, {.index = 4, .buffer = tiles.indices}, spans, masks}
                };
                return rgba32f_pass(harness, std::move(pass), {Step{tiles.gather(uniform.buffer)}});
            };
            const auto render = [&] {
                const auto target = checked(harness.texture(extent, MTLPixelFormatRGBA16Float, MTLTextureUsageRenderTarget));
                const simd_float3 clear = background.xyz * background.w;
                const std::array steps{Step{Render_pass{
                    .label = "vector_render",
                    .colors =
                        {{.texture = target, .clear = MTLClearColorMake(static_cast<double>(clear.x), static_cast<double>(clear.y), static_cast<double>(clear.z), static_cast<double>(background.w))}},
                    .draws = {
                        {.vertex_entry = "vector_quad_vertex",
                            .fragment_entry = "vector_resolve_fragment",
                            .vertex_buffers = {uniform, shapes},
                            .fragment_buffers = {shapes, curves, spans, masks},
                            .primitive = MTLPrimitiveTypeTriangleStrip,
                            .vertex_count = 4U,
                            .instance_count = primitives.size()}
                    }
                }}};
                const auto expand = [](auto... channel) static { return std::array{static_cast<float>(channel)...}; };
                const auto pixels = checked(harness.run(steps).and_then([&](const auto&) { return harness.read_texture<std::array<_Float16, 4>>(target); }));
                return pixels | std::views::transform([&](const auto& texel) { return std::apply(expand, texel); }) | std::ranges::to<std::vector>();
            };
            return pipeline == Pipeline::compute ? compute() : render();
        }
    }
};

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Tile bins preserve painter order and exact compact extents across threadgroups", "[gpu][vector]") {
    const auto count = GENERATE(31U, 32U, 33U, 65U, 65'536U);
    const auto width = GENERATE(45U, 269U);
    CAPTURE(count, width);
    @autoreleasepool {
        const auto harness = checked(Compute_harness::open(TEST_METALLIB));
        const Raster raster{.viewport = {width, 29}, .tile_size = 8, .background = {}};
        const auto columns = (width + raster.tile_size - 1) / raster.tile_size;
        const auto rows = (raster.viewport.y + raster.tile_size - 1) / raster.tile_size;
        const auto primitives = std::views::indices(count) | std::views::transform([width](std::uint32_t primitive) {
            const float x = static_cast<float>(primitive * 13 % (width + 19)) - 10;
            const float y = static_cast<float>(primitive * 7 % 40) - 5;
            return filled(simd_float4{x, y, 6, 4}, static_cast<float>(primitive % 3) * 2);
        }) | std::ranges::to<std::vector>();
        const auto members_at = [&](std::uint32_t tile) {
            const auto row = tile / columns;
            const auto column = tile % columns;
            const auto side = static_cast<float>(raster.tile_size);
            const auto x = static_cast<float>(column) * side;
            const auto y = static_cast<float>(row) * side;
            const auto overlaps = [&](std::uint32_t primitive) {
                const auto& item = primitives[primitive];
                const float expansion = 2 + item.stroke_width / 2;
                return item.bounds.x - expansion <= x + side && item.bounds.x + item.bounds.z + expansion >= x && item.bounds.y - expansion <= y + side
                       && item.bounds.y + item.bounds.w + expansion >= y;
            };
            return std::views::indices(count) | std::views::filter(overlaps) | std::ranges::to<std::vector>();
        };
        const auto members = std::views::indices(columns * rows) | std::views::transform(members_at) | std::ranges::to<std::vector>();
        const auto expected = std::views::concat(members | std::views::join, std::views::single(UINT32_MAX)) | std::ranges::to<std::vector>();
        std::vector<std::size_t> offsets(members.size());
        std::transform_exclusive_scan(members.begin(), members.end(), offsets.begin(), 0UZ, std::plus{}, std::ranges::size);
        const auto settings = raster.uniforms(primitives.size());
        const auto tiles = prepare_bins(harness, settings, primitives);
        const auto uniforms = checked(harness.upload(std::views::single(settings)));
        const auto bins = checked(harness.run(std::array{Step{tiles.gather(uniforms)}}).and_then([&](const auto&) { return harness.read<vector_tile_bin>(tiles.bins); }));
        REQUIRE(bins.size() == members.size());
        const auto observations = std::views::enumerate(std::views::zip(bins, offsets, members));
        std::ranges::for_each(observations, [](const auto& observation) static {
            const auto& [index, values] = observation;
            const auto& [bin, offset, covered] = values;
            CAPTURE(index);
            CHECK(bin.offset == offset);
            CHECK(bin.count == covered.size());
        });
        CHECK_THAT(checked(harness.read<std::uint32_t>(tiles.indices)), Catch::Matchers::RangeEquals(expected));
    }
}

TEST_CASE("Stroke coverage follows pixel intersections above a translucent fill", "[gpu][vector]") {
    const auto pipeline = GENERATE(Pipeline::compute, Pipeline::render);
    const float width = GENERATE(0.25F, 0.5F, 1.0F, 2.0F, 3.0F);
    const float edge = GENERATE(2.0F, 2.25F, 2.5F);
    const simd_float4 bounds{edge, 0, 8, 8};
    constexpr Raster raster{.viewport = {13, 8}};
    const auto pixels = raster.resolve(pipeline, std::array{filled(bounds, width)}, rectangle(bounds));
    std::ranges::for_each(std::views::indices(6UZ), [&](std::size_t col) {
        CAPTURE(pipeline, width, edge, col);
        const auto left = static_cast<float>(col);
        const float green = 0.5F * coverage(left, edge - width / 2, edge + width / 2);
        const float shared = coverage(left, edge, edge + width / 2);
        const float red = 0.5F * std::clamp(left + 1 - edge, 0.0F, 1.0F) - 0.25F * shared;
        CHECK_THAT(pixels[(3UZ * raster.viewport.x) + col], Catch::Matchers::RangeEquals(over_blue(red, green), test::Tolerance{.absolute = half_tolerance}));
    });
}

TEST_CASE("Painter order decides which color covers the overlap while multiply affects only the intersection", "[gpu][vector]") {
    const auto pipeline = GENERATE(Pipeline::compute, Pipeline::render);
    const auto mode = GENERATE(blending_mode_code_multiply, blending_mode_code_normal);
    const auto reverse = GENERATE(false, true);
    constexpr simd_float4 bounds{0, 0, 8, 8};
    const auto layer = [=](bool green) { return filled(bounds, 0.0F, green ? simd_float4{0, 1, 0, 0.25F} : simd_float4{1, 0, 0, 0.5F}, mode); };
    constexpr Raster raster{.viewport = {8, 8}, .background = {}};
    const auto actual = raster.resolve(pipeline, std::array{layer(reverse), layer(!reverse)}, rectangle(bounds));
    const auto overlap = mode == blending_mode_code_normal ? 0.5F * 0.25F : 0.0F;
    const float red = 0.5F * 0.75F + (reverse ? overlap : 0.0F);
    const float green = 0.25F * 0.5F + (reverse ? 0.0F : overlap);
    const std::array expected{red, green, 0.0F, 1 - 0.5F * 0.75F};
    CAPTURE(pipeline, mode, reverse);
    CHECK_THAT(actual, Catch::Matchers::RangeEquals(std::views::repeat(expected, raster.viewport.x * raster.viewport.y)));
}

TEST_CASE("One tile composites 65536 alternating layers in painter order", "[gpu][vector]") {
    constexpr std::uint32_t side = 8;
    constexpr std::uint32_t layers = 1U << 16U;
    constexpr simd_float4 bounds{0, 0, side, side};
    const auto primitives = std::views::indices(layers)
                            | std::views::transform([&](std::uint32_t layer) { return filled(bounds, 0.0F, layer % 2U == 0U ? simd_float4{1, 0, 0, 0.5F} : simd_float4{0, 1, 0, 0.5F}); })
                            | std::ranges::to<std::vector>();
    constexpr Raster raster{.viewport = {side, side}, .tile_size = side, .background = {0, 0, 1, 1}};
    const auto pixels = raster.resolve(Pipeline::compute, primitives, rectangle(bounds));
    const std::array<float, 4> settled{1.0F / 3.0F, 2.0F / 3.0F, 0.0F, 1.0F};
    CHECK_THAT(pixels | std::views::join, Catch::Matchers::RangeEquals(std::views::repeat(settled, side * side) | std::views::join, test::Tolerance{.absolute = 0.002}));
}

TEST_CASE("Even-odd fill cancels a doubled loop and keeps a disconnected contour", "[gpu][vector]") {
    const auto pipeline = GENERATE(Pipeline::compute, Pipeline::render);
    const auto rule = GENERATE(vector_fill_rule_non_zero, vector_fill_rule_even_odd);
    CAPTURE(pipeline, rule);
    constexpr std::uint32_t width = 13;
    constexpr std::uint32_t height = 5;
    constexpr simd_float4 bounds{1, 0, 10, 4};
    const auto loop = pack_chain(corners(simd_float4{1, 1, 4, 3}), bounds);
    const auto second = std::views::concat(corners(simd_float4{7, 0, 4, 3}), std::array<simd_float2, 2>{{{7.00001F, 0.00001F}, {7, 0}}}) | std::ranges::to<std::vector>();
    const auto points = std::views::concat(loop, loop, pack_chain(second, bounds)) | std::ranges::to<std::vector>();
    constexpr Raster raster{.viewport = {width, height}};
    const auto shape = filled(bounds, 0.0F, simd_float4{1, 0, 0, 0.5F}, blending_mode_code_normal, points.size() / 3U, rule);
    const auto pixels = raster.resolve(pipeline, std::array{shape}, points);
    const auto expected = std::views::indices(width * height) | std::views::transform([=](std::uint32_t index) {
        const auto col = index % width;
        const auto row = index / width;
        const bool repeated = rule == vector_fill_rule_non_zero && col >= 1U && col < 5U && row >= 1U && row < 4U;
        const bool disconnected = col >= 7U && col < 11U && row < 3U;
        return over_blue(repeated || disconnected ? 0.5F : 0.0F);
    }) | std::ranges::to<std::vector>();
    CHECK_THAT(pixels | std::views::join, Catch::Matchers::RangeEquals(expected | std::views::join, test::Tolerance{.absolute = half_tolerance}));
}

TEST_CASE("Two quadratic arcs fill the lens between their parabolas", "[gpu][vector]") {
    const auto pipeline = GENERATE(Pipeline::compute, Pipeline::render);
    constexpr std::uint32_t width = 16;
    constexpr std::uint32_t height = 16;
    const std::array<simd_float2, 5> points{{{2.0F, 8.0F}, {8.0F, -2.0F}, {14.0F, 8.0F}, {8.0F, 18.0F}, {2.0F, 8.0F}}};
    const auto primitive = filled(simd_float4{2.0F, -2.0F, 12.0F, 20.0F}, 0.0F, simd_float4{1, 0, 0, 0.5F}, blending_mode_code_normal, (points.size() - 1U) / 2U);
    constexpr Raster raster{.viewport = {width, height}, .tile_size = 8};
    const auto pixels = raster.resolve(pipeline, std::array{primitive}, pack_chain(points, primitive.bounds));
    const auto height_at = [](double x) static { return 5.0 * (1 - std::pow((x - 8) / 6, 2)); };
    std::ranges::for_each(std::views::indices(width * height), [&](std::uint32_t pixel) {
        const auto column = pixel % width;
        const auto row = pixel / width;
        const auto x = static_cast<double>(column);
        const auto y = static_cast<double>(row);
        const auto [low, high] = std::ranges::minmax({height_at(x), height_at(x + 1)});
        const auto offset = std::abs(y + 0.5 - 8);
        const double least = offset + 0.5 < low ? 0.5 - half_tolerance : 0.0;
        const double most = offset - 0.5 > high ? half_tolerance : 0.5;
        const float alpha = pixels[pixel][0];
        CAPTURE(pipeline, x, y);
        CHECK(static_cast<double>(alpha) >= least);
        CHECK(static_cast<double>(alpha) <= most);
        CHECK_THAT(pixels[pixel][1], Catch::Matchers::WithinULP(0.0F, 0));
        CHECK_THAT(pixels[pixel][2] + alpha / 4, Catch::Matchers::WithinAbs(0.25, half_tolerance));
        CHECK_THAT(pixels[pixel][3], Catch::Matchers::WithinAbs(0.25 + 0.75 * static_cast<double>(alpha), half_tolerance));
    });
}

TEST_CASE("Nested clips mask the composed fill and stroke over their shared pixel area", "[gpu][vector]") {
    const auto pipeline = GENERATE(Pipeline::compute, Pipeline::render);
    constexpr std::uint32_t width = 12;
    constexpr std::uint32_t height = 8;
    const simd_float4 shape{0, 0, width, height};
    const simd_float4 clip_x{2.25F, 0, 6, height};
    const simd_float4 clip_y{0, 1.25F, width, 4};
    const simd_float4 frame_x{clip_x.x, clip_x.y, 7, height};
    const simd_float4 frame_y{clip_y.x, clip_y.y, width, 7};
    const std::array paths{rectangle(shape), pack_chain(corners(clip_x), frame_x), pack_chain(corners(clip_y), frame_y)};
    const auto opacity = GENERATE(0.0F, 0.375F, 1.0F);
    const auto stroke = GENERATE(0.0F, 4.0F);
    const std::array clips{
        vector_clip{.bounds = frame_x, .point_offset = static_cast<std::uint32_t>(paths[0].size()), .quad_count = 4, .opacity = opacity, .fill_rule = vector_fill_rule_non_zero},
        vector_clip{.bounds = frame_y, .point_offset = static_cast<std::uint32_t>(paths[0].size() + paths[1].size()), .quad_count = 4, .opacity = 0.5F, .fill_rule = vector_fill_rule_even_odd}
    };
    constexpr Raster raster{.viewport = {width, height}};
    const auto pixels = raster.resolve(pipeline, std::array{filled(shape, stroke)}, paths | std::views::join | std::ranges::to<std::vector>(), clips);
    const auto expected = std::views::indices(std::size_t(width) * height) | std::views::transform([=](std::size_t index) {
        const float coverage_x = coverage(static_cast<float>(index % width), clip_x.x, clip_x.x + clip_x.z);
        const auto row = index / width;
        const float coverage_y = coverage(static_cast<float>(row), clip_y.y, clip_y.y + clip_y.w);
        const float clip = 0.5F * opacity * coverage_x * coverage_y;
        const float stroke_alpha = static_cast<float>(row) < 0.5F * stroke ? 0.5F : 0.0F;
        return over_blue(clip * 0.5F * (1.0F - stroke_alpha), clip * stroke_alpha);
    }) | std::ranges::to<std::vector>();
    CAPTURE(pipeline, opacity, stroke);
    CHECK_THAT(pixels | std::views::join, Catch::Matchers::RangeEquals(expected | std::views::join, test::Tolerance{.absolute = half_tolerance}));
}

TEST_CASE("Coincident path and clip edges preserve shared area and exclude opposite interiors", "[gpu][vector]") {
    const auto pipeline = GENERATE(Pipeline::compute, Pipeline::render);
    const bool same = GENERATE(false, true);
    constexpr simd_float4 bounds{2.375F, 0, 6, 8};
    const simd_float4 mask = same ? bounds : simd_float4{0, 0, bounds.x, 8};
    const std::array paths{rectangle(bounds), rectangle(mask)};
    const std::array clips{vector_clip{.bounds = mask, .point_offset = static_cast<std::uint32_t>(paths[0].size()), .quad_count = 4, .opacity = 1, .fill_rule = vector_fill_rule_non_zero}};
    constexpr Raster raster{.viewport = {10, 8}, .background = {}};
    const auto pixels = raster.resolve(pipeline, std::array{filled(bounds, 0.125F)}, paths | std::views::join | std::ranges::to<std::vector>(), clips);
    const float green = 0.5F * 0.0625F;
    const float red = same ? 0.5F * (0.625F - green) : 0.0F;
    CAPTURE(pipeline, same);
    CHECK_THAT(pixels[3UZ * raster.viewport.x + 2], Catch::Matchers::RangeEquals(std::array{red, green, 0.0F, red + green}, test::Tolerance{.absolute = half_tolerance}));
}

TEST_CASE("Dissolve selects opaque ink or untouched backdrop at the ink's coverage rate", "[gpu][vector]") {
    const auto pipeline = GENERATE(Pipeline::compute, Pipeline::render);
    CAPTURE(pipeline);
    constexpr std::uint32_t side = 64;
    constexpr simd_float4 bounds{0, 0, side, side};
    const auto primitive = filled(bounds, 0.0F, simd_float4{1, 0, 0, 0.25F}, blending_mode_code_dissolve);
    constexpr Raster raster{.viewport = {side, side}, .tile_size = 16, .background = {0, 0, 1, 1}};
    const auto pixels = raster.resolve(pipeline, std::array{primitive}, rectangle(bounds));
    constexpr std::array<float, 4> ink{1, 0, 0, 1};
    constexpr std::array<float, 4> backdrop{0, 0, 1, 1};
    const auto marked = std::ranges::count(pixels, ink);
    const auto kept = std::ranges::count(pixels, backdrop);
    CHECK(marked + kept == std::ssize(pixels));
    CHECK(marked >= 886);
    CHECK(marked <= 1162);
}

}
