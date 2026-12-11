#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <optional>
#include <ranges>
#include <span>
#include <string_view>
#include <tuple>
#include <vector>

#include "catch2/matchers.hpp"
#include "metal/compute_harness.hpp"

extern "C" {
#include "graphics/shading/primitives.h"
#include "graphics/vector/vector.h"
}

namespace {

using rasm::test::approx_vec;
using rasm::test::expected_value;
using rasm::test::metal::Buffer_binding;
using rasm::test::metal::Compute_error;
using rasm::test::metal::Compute_harness;
using rasm::test::metal::Texture_binding;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::array<float, 4> backdrop{0.0F, 0.0F, 0.25F, 0.25F};
constexpr std::array<float, 4> red_over_blue{0.5F, 0.0F, 0.125F, 0.625F};
constexpr double half_tolerance = 0.0005;

// --- [OPERATIONS] ----------------------------------------------------------------------

inline constexpr auto checked = [](auto result) {
    INFO(result.error_or(Compute_error{}).detail);
    REQUIRE(result.has_value());
    return *std::move(result);
};

inline constexpr auto buffer_for = [](const Compute_harness& harness, const auto& values) { return checked(harness.buffer(std::as_bytes(std::span{values}))); };

inline constexpr auto texture_pass =
    [](const Compute_harness& harness, std::string_view entry, MTLSize extent, std::span<const Buffer_binding> buffers, std::span<const std::array<float, 4>> input_pixels = {}) {
        const id<MTLTexture> output = checked(harness.texture(extent, MTLPixelFormatRGBA32Float, MTLTextureUsageShaderWrite));
        const std::vector<Texture_binding> textures =
            input_pixels.empty() ? std::vector<Texture_binding>{Texture_binding{.index = 0, .texture = output}}
                                 : std::vector<Texture_binding>{
                                       Texture_binding{.index = 0, .texture = output},
                                       Texture_binding{.index = 1, .texture = checked(harness.texture(extent, MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead, std::as_bytes(input_pixels)))},
                                   };
        const auto dispatched = harness.dispatch(entry, extent, buffers, std::nullopt, textures);
        INFO(dispatched.error_or(Compute_error{}).detail);
        REQUIRE_THAT(dispatched, expected_value());
        return checked(harness.read_texture<std::array<float, 4>>(output));
    };

inline constexpr auto assert_pixels = [](std::span<const std::array<float, 4>> actual, std::span<const std::array<float, 4>> expected, double tolerance) {
    REQUIRE(actual.size() == expected.size());
    std::ranges::for_each(std::views::zip(std::views::iota(std::size_t{0}, actual.size()), actual, expected), [&](const auto& pair) {
        const auto& [index, received, wanted] = pair;
        CAPTURE(index);
        CHECK_THAT(received, approx_vec(wanted, tolerance, 0.0));
    });
};

inline constexpr auto pack_point16 = [](const simd_float2 point, const simd_float4 bounds, bool curve) {
    const auto quantize = [](float coordinate, float origin, float extent) {
        return extent > 0.0F ? static_cast<std::uint32_t>(std::lround(std::clamp((coordinate - origin) / extent, 0.0F, 1.0F) * 32767.0F)) : 0U;
    };
    return quantize(point.x, bounds.x, bounds.z) | (curve ? 0x8000U : 0U) | (quantize(point.y, bounds.y, bounds.w) << 16U);
};

inline constexpr auto pack_chain = [](std::span<const simd_float2> points, simd_float4 bounds) {
    return std::views::iota(0UZ, (points.size() - 1UZ) / 2UZ)
           | std::views::transform([=](std::size_t quad) {
                 return std::array{pack_point16(points[2UZ * quad], bounds, false), pack_point16(points[(2UZ * quad) + 1UZ], bounds, true), pack_point16(points[(2UZ * quad) + 2UZ], bounds, false)};
             })
           | std::views::join
           | std::ranges::to<std::vector>();
};

inline constexpr auto tile_count_of = [](rasm_vector_tile_uniforms uniforms) static {
    return std::size_t(((uniforms.viewport_width - 1U) / uniforms.tile_size) + 1U) * std::size_t(((uniforms.viewport_height - 1U) / uniforms.tile_size) + 1U);
};

inline constexpr auto compact = [](const Compute_harness& harness,
                                   const rasm_vector_tile_uniforms uniforms,
                                   std::span<const rasm_vector_primitive> primitives,
                                   std::span<const std::uint32_t> molecules,
                                   std::span<const std::uint32_t> initial,
                                   std::span<const rasm_vector_clip_span> clip_spans = {},
                                   std::span<const rasm_vector_clip> clips = {}) {
    const std::size_t tiles = tile_count_of(uniforms);
    const std::vector<rasm_vector_tile_bin> bins(tiles);
    const std::vector<rasm_vector_clip_span> unclipped(primitives.size());
    const std::array empty_clips{rasm_vector_clip{}};
    const std::array bindings{
        Buffer_binding{.index = 0, .buffer = buffer_for(harness, std::array{uniforms})},
        Buffer_binding{.index = 1, .buffer = buffer_for(harness, primitives)},
        Buffer_binding{.index = 2, .buffer = buffer_for(harness, molecules)},
        Buffer_binding{.index = 3, .buffer = buffer_for(harness, bins)},
        Buffer_binding{.index = 4, .buffer = buffer_for(harness, initial)},
        Buffer_binding{.index = 5, .buffer = buffer_for(harness, clip_spans.empty() ? std::span<const rasm_vector_clip_span>(unclipped) : clip_spans)},
        Buffer_binding{.index = 6, .buffer = buffer_for(harness, clips.empty() ? std::span<const rasm_vector_clip>(empty_clips) : clips)},
    };
    const MTLSize group = MTLSizeMake(32, 1, 1);
    REQUIRE_THAT(harness.dispatch("vector_tile_count", MTLSizeMake(tiles * group.width, 1, 1), bindings, group), expected_value());
    REQUIRE_THAT(harness.dispatch("vector_tile_prefix", group, bindings, group), expected_value());
    REQUIRE_THAT(harness.dispatch("vector_tile_scatter", MTLSizeMake(tiles * group.width, 1, 1), bindings, group), expected_value());
    return bindings;
};

inline constexpr auto rasterize_chain = [](const Compute_harness& harness, const rasm_vector_tile_uniforms uniforms, const rasm_vector_primitive primitive, std::span<const simd_float2> chain) {
    const auto molecules = pack_chain(chain, primitive.bounds);
    const std::vector<std::uint32_t> initial(tile_count_of(uniforms));
    const auto bindings = compact(harness, uniforms, std::array{primitive}, molecules, initial);
    return texture_pass(harness, "vector_resolve_compute", MTLSizeMake(uniforms.viewport_width, uniforms.viewport_height, 1), bindings);
};

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Tile count, prefix and scatter preserve painter order and exact compact extents across SIMD blocks", "[gpu][vector]") {
    @autoreleasepool {
        const auto harness = checked(Compute_harness::open(RASM_TEST_METALLIB));
        constexpr std::uint32_t tile_size = 8;
        constexpr std::uint32_t tiles_per_axis = 6;
        constexpr std::uint32_t viewport = tiles_per_axis * tile_size;
        constexpr auto sentinel = UINT32_MAX;
        const std::array<simd_float4, 6> bounds{{{2, 2, 1, 1}, {11, 2, 1, 1}, {3, 3, 1, 1}, {4, 4, 1, 1}, {10, 10, 1, 1}, {12, 12, 1, 1}}};
        const std::array widths{0.0F, 0.0F, 0.0F, 0.0F, 0.0F, 2.0F};
        const auto visible = std::views::zip(bounds, widths)
                             | std::views::transform([](const auto& row) {
                                   const auto& [box, width] = row;
                                   return rasm_vector_primitive{
                                       .bounds = box,
                                       .fill_color = {},
                                       .stroke_color = {},
                                       .molecule_offset = 0,
                                       .quad_count = 0,
                                       .stroke_width = width,
                                       .fill_rule = rasm_vector_fill_rule_non_zero,
                                       .blend_mode = blending_mode_code_normal,
                                   };
                               })
                             | std::ranges::to<std::vector>();
        const rasm_vector_primitive offscreen{
            .bounds = {-100, -100, 1, 1},
            .fill_color = {},
            .stroke_color = {},
            .molecule_offset = 0,
            .quad_count = 0,
            .stroke_width = 0,
            .fill_rule = rasm_vector_fill_rule_non_zero,
            .blend_mode = blending_mode_code_normal,
        };
        const auto primitives = std::views::indices(visible.size() + 33UZ)
                                | std::views::transform([&](std::size_t index) { return index < visible.size()           ? visible[index]
                                                                                        : index == visible.size() + 32UZ ? visible.front()
                                                                                                                         : offscreen; })
                                | std::ranges::to<std::vector>();
        const auto uniforms = rasm_vector_tile_uniforms{
            .background_color = {},
            .viewport_width = viewport,
            .viewport_height = viewport,
            .tile_size = tile_size,
            .primitive_count = static_cast<std::uint32_t>(primitives.size()),
        };
        constexpr std::array expected_indices{0U, 2U, 3U, 4U, 38U, 1U, 4U, 4U, 4U, 5U, 5U, 5U, 5U, sentinel};
        const std::array<std::uint32_t, std::size_t{tiles_per_axis} * std::size_t{tiles_per_axis}> expected_counts{
            5U,
            2U,
            0U,
            0U,
            0U,
            0U,
            1U,
            2U,
            1U,
            0U,
            0U,
            0U,
            0U,
            1U,
            1U,
            0U,
            0U,
            0U,
        };
        const std::vector<std::uint32_t> initial(expected_indices.size(), sentinel);
        const auto bindings = compact(harness, uniforms, primitives, std::array{0U}, initial);
        const auto bins = checked(harness.read<rasm_vector_tile_bin>(bindings[3].buffer));
        REQUIRE(bins.size() == expected_counts.size());
        std::ranges::for_each(std::views::zip(std::views::indices(bins.size()), bins, expected_counts), [&](const auto& row) {
            const auto [index, bin, count] = row;
            CAPTURE(index);
            const auto offset = std::ranges::fold_left(expected_counts | std::views::take(index), 0U, std::plus{});
            CHECK(bin.offset == offset);
            CHECK(bin.count == count);
        });
        REQUIRE_THAT(checked(harness.read<std::uint32_t>(bindings[4].buffer)), Catch::Matchers::RangeEquals(expected_indices));
    }
}

TEST_CASE("Vector coverage distinguishes winding parity and stroke-width boundaries in source-over compositing", "[gpu][vector]") {
    @autoreleasepool {
        const auto [rule, field, width, mode, expected] = GENERATE(table<rasm_vector_fill_rule, simd_float2, float, std::uint16_t, std::array<float, 4>>({
            {rasm_vector_fill_rule_non_zero, simd_float2{2, 2}, 0, blending_mode_code_normal, red_over_blue},
            {rasm_vector_fill_rule_even_odd, simd_float2{2, 2}, 0, blending_mode_code_normal, backdrop},
            {rasm_vector_fill_rule_non_zero, simd_float2{-1, 2}, 0, blending_mode_code_normal, red_over_blue},
            {rasm_vector_fill_rule_non_zero, simd_float2{0, 0}, 0, blending_mode_code_normal, std::array<float, 4>{0.25F, 0, 0.1875F, 0.4375F}},
            {rasm_vector_fill_rule_non_zero, simd_float2{0, 0}, 0.5F, blending_mode_code_normal, std::array<float, 4>{0.15625F, 0.375F, 0.1171875F, 0.6484375F}},
            {rasm_vector_fill_rule_non_zero, simd_float2{0, 0.5F}, 2, blending_mode_code_normal, std::array<float, 4>{0, 0.5F, 0.125F, 0.625F}},
            {rasm_vector_fill_rule_non_zero, simd_float2{0, 1}, 2, blending_mode_code_normal, std::array<float, 4>{0, 0.25F, 0.1875F, 0.4375F}},
            {rasm_vector_fill_rule_non_zero, simd_float2{0, 1.5F}, 2, blending_mode_code_normal, backdrop},
            {rasm_vector_fill_rule_non_zero, simd_float2{2, 2}, 0, blending_mode_code_multiply, std::array<float, 4>{0.375F, 0, 0.125F, 0.625F}},
            {rasm_vector_fill_rule_non_zero, simd_float2{2, 2}, 0, blending_mode_code_dissolve, backdrop},
        }));
        CAPTURE(rule, field.x, field.y, width, mode);
        const auto harness = checked(Compute_harness::open(RASM_TEST_METALLIB));
        const std::array primitive{
            rasm_vector_primitive{
                .bounds = {},
                .fill_color = {1, 0, 0, 0.5F},
                .stroke_color = {0, 1, 0, 0.5F},
                .molecule_offset = 0,
                .quad_count = 0,
                .stroke_width = width,
                .fill_rule = rule,
                .blend_mode = mode,
            },
        };
        const auto output = buffer_for(harness, std::array{std::array<float, 4>{-1, -1, -1, -1}});
        const std::array bindings{
            Buffer_binding{.index = 0, .buffer = buffer_for(harness, primitive)},
            Buffer_binding{.index = 1, .buffer = buffer_for(harness, std::array{field})},
            Buffer_binding{.index = 2, .buffer = buffer_for(harness, std::array{backdrop})},
            Buffer_binding{.index = 3, .buffer = output},
        };
        REQUIRE_THAT(harness.dispatch("vector_composite_probe", MTLSizeMake(1, 1, 1), bindings), expected_value());
        assert_pixels(checked(harness.read<std::array<float, 4>>(output)), std::array<std::array<float, 4>, 1>{expected}, half_tolerance);
    }
}

TEST_CASE("Compute resolve applies parity to repeated and disconnected contours without connecting quantized records", "[gpu][vector]") {
    @autoreleasepool {
        const auto rule = GENERATE(rasm_vector_fill_rule_non_zero, rasm_vector_fill_rule_even_odd);
        CAPTURE(rule);
        const auto harness = checked(Compute_harness::open(RASM_TEST_METALLIB));
        constexpr std::uint32_t width = 13;
        constexpr std::uint32_t height = 5;
        const std::array<simd_float2, 17> first{{{1, 1}, {3, 1}, {5, 1}, {5, 2.5F}, {5, 4}, {3, 4}, {1, 4}, {1, 2.5F}, {1, 1}, {3, 1}, {5, 1}, {5, 2.5F}, {5, 4}, {3, 4}, {1, 4}, {1, 2.5F}, {1, 1}}};
        const std::array<simd_float2, 11> second{{{7, 0}, {9, 0}, {11, 0}, {11, 1.5F}, {11, 3}, {9, 3}, {7, 3}, {7, 1.5F}, {7, 0}, {7.00001F, 0.00001F}, {7, 0}}};
        const simd_float4 bounds{1, 0, 10, 4};
        const auto molecules = std::array{pack_chain(first, bounds), pack_chain(second, bounds)} | std::views::join | std::ranges::to<std::vector>();
        const std::array primitives{
            rasm_vector_primitive{
                .bounds = bounds,
                .fill_color = {1, 0, 0, 0.5F},
                .stroke_color = {},
                .molecule_offset = 0,
                .quad_count = static_cast<std::uint32_t>(molecules.size() / 3U),
                .stroke_width = 0,
                .fill_rule = rule,
                .blend_mode = blending_mode_code_normal,
            },
        };
        constexpr std::uint32_t tile_size = 4U;
        const rasm_vector_tile_uniforms uniforms{.background_color = {0, 0, 1, 0.25F}, .viewport_width = width, .viewport_height = height, .tile_size = tile_size, .primitive_count = 1};
        const auto bindings =
            compact(harness, uniforms, primitives, molecules, std::array<std::uint32_t, std::size_t(((width - 1U) / tile_size) + 1U) * std::size_t(((height - 1U) / tile_size) + 1U)>{});
        const auto pixels = texture_pass(harness, "vector_resolve_compute", MTLSizeMake(width, height, 1), bindings);
        const auto expected = std::views::iota(0U, width * height)
                              | std::views::transform([=](std::uint32_t index) {
                                    const auto col = index % width;
                                    const auto row = index / width;
                                    const bool repeated = rule == rasm_vector_fill_rule_non_zero && col >= 1U && col < 5U && row >= 1U && row < 4U;
                                    const bool disconnected = col >= 7U && col < 11U && row < 3U;
                                    return repeated || disconnected ? red_over_blue : backdrop;
                                })
                              | std::ranges::to<std::vector>();
        assert_pixels(pixels, expected, half_tolerance);
    }
}

TEST_CASE("Compute resolve applies nonzero and even-odd fill to self-intersecting pentagram and figure-eight", "[gpu][vector]") {
    @autoreleasepool {
        const auto [vertices, landmarks] = GENERATE(table<std::vector<std::array<float, 2>>, std::array<std::tuple<int, int, int>, 3>>({
            {{{0, 5}, {-3, -4}, {5, 2}, {-5, 2}, {3, -4}}, {std::tuple<int, int, int>{0, 0, 2}, std::tuple<int, int, int>{0, 3, 1}, std::tuple<int, int, int>{0, 6, 0}}},
            {{{-2, -2}, {2, 2}, {-2, 2}, {2, -2}}, {std::tuple<int, int, int>{0, -1, 1}, std::tuple<int, int, int>{0, 1, 1}, std::tuple<int, int, int>{0, 4, 0}}},
        }));
        const auto rule = GENERATE(rasm_vector_fill_rule_non_zero, rasm_vector_fill_rule_even_odd);
        CAPTURE(vertices, rule);
        constexpr std::uint32_t side = 13;
        constexpr auto center = int(side / 2);
        constexpr float offset = float(center) + 0.5F;
        const auto placed = [](std::array<float, 2> point) static { return simd_float2{point[0] + offset, point[1] + offset}; };
        auto points = std::views::iota(0UZ, vertices.size())
                      | std::views::transform([&](std::size_t idx) {
                            const auto start = placed(vertices[idx]);
                            const auto finish = placed(vertices[(idx + 1) % vertices.size()]);
                            return std::array{start, (start + finish) / 2.0F};
                        })
                      | std::views::join
                      | std::ranges::to<std::vector>();
        points.push_back(placed(vertices.front()));
        const auto bounds_x = std::ranges::minmax(vertices | std::views::transform([](std::array<float, 2> point) static { return point[0]; }));
        const auto bounds_y = std::ranges::minmax(vertices | std::views::transform([](std::array<float, 2> point) static { return point[1]; }));
        const std::array primitives{
            rasm_vector_primitive{
                .bounds = {bounds_x.min + offset, bounds_y.min + offset, bounds_x.max - bounds_x.min, bounds_y.max - bounds_y.min},
                .fill_color = {1, 0, 0, 0.5F},
                .stroke_color = {},
                .molecule_offset = 0,
                .quad_count = static_cast<std::uint32_t>((points.size() - 1U) / 2U),
                .stroke_width = 0,
                .fill_rule = rule,
                .blend_mode = blending_mode_code_normal,
            },
        };
        const std::array uniforms{rasm_vector_tile_uniforms{.background_color = {0, 0, 1, 0.25F}, .viewport_width = side, .viewport_height = side, .tile_size = 4, .primitive_count = 1}};
        const auto harness = checked(Compute_harness::open(RASM_TEST_METALLIB));
        const auto pixels = rasterize_chain(harness, uniforms.front(), primitives.front(), points);
        REQUIRE(pixels.size() == side * side);
        std::ranges::for_each(landmarks, [&](const auto& landmark) {
            const auto [column, row, winding] = landmark;
            CAPTURE(column, row, winding);
            const auto index = (std::size_t(row + center) * side) + std::size_t(column + center);
            const bool covered = rule == rasm_vector_fill_rule_non_zero ? winding != 0 : winding % 2 != 0;
            CHECK_THAT(pixels[index], approx_vec(covered ? red_over_blue : backdrop, half_tolerance, 0.0));
        });
    }
}

TEST_CASE("Compute resolve rasterizes a curved quadratic Bezier lens against its parabolic interior", "[gpu][vector]") {
    @autoreleasepool {
        constexpr std::uint32_t width = 16;
        constexpr std::uint32_t height = 16;
        const std::array<simd_float2, 5> points{{{2.0F, 8.0F}, {8.0F, -2.0F}, {14.0F, 8.0F}, {8.0F, 18.0F}, {2.0F, 8.0F}}};
        const std::array primitives{
            rasm_vector_primitive{
                .bounds = {2.0F, -2.0F, 12.0F, 20.0F},
                .fill_color = {1, 0, 0, 0.5F},
                .stroke_color = {},
                .molecule_offset = 0,
                .quad_count = static_cast<std::uint32_t>((points.size() - 1U) / 2U),
                .stroke_width = 0,
                .fill_rule = rasm_vector_fill_rule_non_zero,
                .blend_mode = blending_mode_code_normal,
            },
        };
        const std::array uniforms{rasm_vector_tile_uniforms{.background_color = {0, 0, 1, 0.25F}, .viewport_width = width, .viewport_height = height, .tile_size = 8, .primitive_count = 1}};
        const auto harness = checked(Compute_harness::open(RASM_TEST_METALLIB));
        const auto pixels = rasterize_chain(harness, uniforms.front(), primitives.front(), points);
        const auto landmarks =
            std::array{std::tuple{8U, 8U, true}, std::tuple{8U, 4U, true}, std::tuple{8U, 11U, true}, std::tuple{8U, 1U, false}, std::tuple{8U, 14U, false}, std::tuple{3U, 4U, false}};
        for (const auto [col, row, inside] : landmarks) {
            const double px = double(col) + 0.5;
            const double py = double(row) + 0.5;
            const double norm_x = (px - 8.0) / 6.0;
            const double half_height = 5.0 * (1.0 - (norm_x * norm_x));
            REQUIRE((std::abs(py - 8.0) < half_height) == inside);
            CAPTURE(col, row, inside);
            CHECK_THAT(pixels[(row * width) + col], approx_vec(inside ? red_over_blue : backdrop, half_tolerance, 0.0));
        }
    }
}

}

TEST_CASE("Nested vector clips multiply antialiased masks without changing painter order or uncovered pixels", "[gpu][vector]") {
    @autoreleasepool {
        constexpr std::uint32_t width = 12;
        constexpr std::uint32_t height = 8;
        constexpr std::uint32_t tile_size = 4;
        const auto make_rectangle = [](simd_float4 bounds) {
            const simd_float2 lo{bounds.x, bounds.y};
            const simd_float2 hi{bounds.x + bounds.z, bounds.y + bounds.w};
            const std::array<simd_float2, 9> path{
                {
                    lo,
                    {0.5F * (lo.x + hi.x), lo.y},
                    {hi.x, lo.y},
                    {hi.x, 0.5F * (lo.y + hi.y)},
                    hi,
                    {0.5F * (lo.x + hi.x), hi.y},
                    {lo.x, hi.y},
                    {lo.x, 0.5F * (lo.y + hi.y)},
                    lo,
                },
            };
            return pack_chain(path, bounds);
        };
        const simd_float4 shape{0, 0, width, height};
        const simd_float4 clip_x{2.25F, 0, 6, height};
        const simd_float4 clip_y{0, 1.25F, width, 4};
        const auto molecules = std::array{make_rectangle(shape), make_rectangle(clip_x), make_rectangle(clip_y)} | std::views::join | std::ranges::to<std::vector>();
        const std::array primitives{
            rasm_vector_primitive{
                .bounds = shape,
                .fill_color = {1, 0, 0, 0.5F},
                .stroke_color = {},
                .molecule_offset = 0,
                .quad_count = 4,
                .stroke_width = 0,
                .fill_rule = rasm_vector_fill_rule_non_zero,
                .blend_mode = blending_mode_code_normal,
            },
        };
        const std::array clips{
            rasm_vector_clip{.bounds = clip_x, .molecule_offset = 12, .quad_count = 4, .fill_rule = rasm_vector_fill_rule_non_zero, .opacity = 1.0F},
            rasm_vector_clip{.bounds = clip_y, .molecule_offset = 24, .quad_count = 4, .fill_rule = rasm_vector_fill_rule_even_odd, .opacity = 1.0F},
        };
        const std::array clip_spans{rasm_vector_clip_span{.offset = 0, .count = 2}};
        const rasm_vector_tile_uniforms uniforms{.background_color = {0, 0, 1, 0.25F}, .viewport_width = width, .viewport_height = height, .tile_size = tile_size, .primitive_count = 1};
        const auto harness = checked(Compute_harness::open(RASM_TEST_METALLIB));
        const auto bindings = compact(harness, uniforms, primitives, molecules, std::array<std::uint32_t, std::size_t{width / tile_size} * std::size_t{height / tile_size}>{}, clip_spans, clips);
        const auto pixels = texture_pass(harness, "vector_resolve_compute", MTLSizeMake(width, height, 1), bindings);
        const auto expected = std::views::indices(std::size_t(width) * height)
                              | std::views::transform([](std::size_t index) {
                                    const std::size_t col = index % width;
                                    const std::size_t row = index / width;
                                    const float px = float(col) + 0.5F;
                                    const float py = float(row) + 0.5F;
                                    const float coverage_x = std::clamp(0.5F + std::min(px - 2.25F, 8.25F - px), 0.0F, 1.0F);
                                    const float coverage_y = std::clamp(0.5F + std::min(py - 1.25F, 5.25F - py), 0.0F, 1.0F);
                                    const float alpha = 0.5F * coverage_x * coverage_y;
                                    return std::array{alpha, 0.0F, 0.25F * (1.0F - alpha), alpha + (0.25F * (1.0F - alpha))};
                                })
                              | std::ranges::to<std::vector>();
        assert_pixels(pixels, expected, half_tolerance);
    }
}
