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
#include "compute_shader_types.h"
#include "metal/compute_harness.hpp"
#include "metal/shaders/compute/analysis/sorting.h"

namespace {

using namespace rasm::test::metal;
using rasm::test::ApproxVec;
using rasm::test::ExpectedValue;
using Pixel = std::array<float, 4>;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr Pixel backdrop{0.0F, 0.0F, 0.25F, 0.25F};
constexpr Pixel red_over_blue{0.5F, 0.0F, 0.125F, 0.625F};
constexpr double half_tolerance = 0.0005;
constexpr double float_tolerance = 0.000002;

// --- [OPERATIONS] ----------------------------------------------------------------------

inline constexpr auto checked = [](auto result) {
    INFO(result.error_or(Compute_error{}).detail);
    REQUIRE(result.has_value());
    return *std::move(result);
};

inline constexpr auto buffer_for = [](const Compute_harness& harness, const auto& values) { return checked(harness.buffer(std::as_bytes(std::span{values}))); };

inline constexpr auto texture_pass = [](const Compute_harness& harness, std::string_view entry, MTLSize extent, std::span<const Buffer_binding> buffers, std::span<const Pixel> input_pixels = {}) {
    const id<MTLTexture> output = checked(harness.texture(extent, MTLPixelFormatRGBA32Float, MTLTextureUsageShaderWrite));
    const std::array single_texture{Texture_binding{.index = 0, .texture = output}};
    if (input_pixels.empty()) {
        const auto dispatched = harness.dispatch(entry, extent, buffers, std::nullopt, single_texture);
        INFO(dispatched.error_or(Compute_error{}).detail);
        REQUIRE_THAT(dispatched, ExpectedValue());
        return checked(harness.read_texture<Pixel>(output));
    }
    const id<MTLTexture> input = checked(harness.texture(extent, MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead, std::as_bytes(input_pixels)));
    const std::array pair_textures{Texture_binding{.index = 0, .texture = output}, Texture_binding{.index = 1, .texture = input}};
    const auto dispatched = harness.dispatch(entry, extent, buffers, std::nullopt, pair_textures);
    INFO(dispatched.error_or(Compute_error{}).detail);
    REQUIRE_THAT(dispatched, ExpectedValue());
    return checked(harness.read_texture<Pixel>(output));
};

inline constexpr auto assert_pixels = [](std::span<const Pixel> actual, std::span<const Pixel> expected, double tolerance) {
    REQUIRE(actual.size() == expected.size());
    std::ranges::for_each(std::views::zip(std::views::iota(std::size_t{0}, actual.size()), actual, expected), [&](const auto& pair) {
        const auto& [index, received, wanted] = pair;
        CAPTURE(index);
        CHECK_THAT(received, ApproxVec(wanted, tolerance, 0.0));
    });
};

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Tile bins preserve primitive order, truncate at capacity and leave unallocated slots untouched", "[gpu][vector]") {
    @autoreleasepool {
        const auto harness = checked(Compute_harness::open(RASM_TEST_METALLIB));
        constexpr std::uint32_t tile_size = 8;
        constexpr std::uint32_t viewport = 2 * tile_size;
        constexpr auto sentinel = UINT32_MAX;
        const std::array<simd_float4, 6> bounds{{{2, 2, 1, 1}, {11, 2, 1, 1}, {3, 3, 1, 1}, {4, 4, 1, 1}, {10, 10, 1, 1}, {12, 12, 1, 1}}};
        const std::array widths{0.0F, 0.0F, 0.0F, 0.0F, 0.0F, 4.0F};
        const auto primitives = std::views::zip(bounds, widths)
                                | std::views::transform([](const auto& row) {
                                      const auto& [box, width] = row;
                                      return rasm_vector_primitive{
                                          .bounds = box, .fill_color = {}, .stroke_color = {}, .point_offset = 0, .point_count = 0, .stroke_width = width, .fill_rule = rasm_vector_fill_rule_non_zero};
                                  })
                                | std::ranges::to<std::vector>();
        const std::array uniforms{rasm_vector_tile_uniforms{
            .background_color = {}, .viewport_width = viewport, .viewport_height = viewport, .tile_size = tile_size, .primitive_count = static_cast<std::uint32_t>(primitives.size())}};
        const std::array bins{rasm_vector_tile_bin{1, 2}, rasm_vector_tile_bin{5, 3}, rasm_vector_tile_bin{10, 1}, rasm_vector_tile_bin{13, 0}};
        const std::vector<std::uint32_t> initial(15, sentinel);
        const auto bin_buffer = buffer_for(harness, bins);
        const auto slots = buffer_for(harness, initial);
        const std::array bindings{Buffer_binding{.index = 0, .buffer = buffer_for(harness, uniforms)},
                                  Buffer_binding{.index = 1, .buffer = buffer_for(harness, primitives)},
                                  Buffer_binding{.index = 2, .buffer = bin_buffer},
                                  Buffer_binding{.index = 3, .buffer = slots}};
        REQUIRE_THAT(harness.dispatch("vector_tile_bin", MTLSizeMake(2, 2, 1), bindings), ExpectedValue());
        const auto result = checked(harness.read<rasm_vector_tile_bin>(bin_buffer));
        REQUIRE(result.size() == bins.size());
        const std::array expected_counts{2U, 3U, 1U, 0U};
        std::ranges::for_each(std::views::zip(result, bins, expected_counts), [](const auto& row) {
            const auto& [actual, before, count] = row;
            CAPTURE(before.offset, before.count);
            CHECK(actual.offset == before.offset);
            CHECK(actual.count == count);
        });
        const std::array expected{sentinel, 0U, 2U, sentinel, sentinel, 1U, 4U, 5U, sentinel, sentinel, 4U, sentinel, sentinel, sentinel, sentinel};
        REQUIRE_THAT(checked(harness.read<std::uint32_t>(slots)), Catch::Matchers::RangeEquals(expected));
    }
}

TEST_CASE("Vector coverage distinguishes winding parity and stroke-width boundaries in source-over compositing", "[gpu][vector]") {
    @autoreleasepool {
        const auto [rule, field, width, expected] = GENERATE(table<rasm_vector_fill_rule, simd_float2, float, Pixel>({
            {rasm_vector_fill_rule_non_zero, simd_float2{2, 2}, 0, red_over_blue},
            {rasm_vector_fill_rule_even_odd, simd_float2{2, 2}, 0, backdrop},
            {rasm_vector_fill_rule_non_zero, simd_float2{-1, 2}, 0, red_over_blue},
            {rasm_vector_fill_rule_non_zero, simd_float2{0, 0}, 0, Pixel{0.25F, 0, 0.1875F, 0.4375F}},
            {rasm_vector_fill_rule_non_zero, simd_float2{0, 0}, 0.5F, Pixel{0.15625F, 0.375F, 0.1171875F, 0.6484375F}},
            {rasm_vector_fill_rule_non_zero, simd_float2{0, 0.5F}, 2, Pixel{0, 0.5F, 0.125F, 0.625F}},
            {rasm_vector_fill_rule_non_zero, simd_float2{0, 1}, 2, Pixel{0, 0.25F, 0.1875F, 0.4375F}},
            {rasm_vector_fill_rule_non_zero, simd_float2{0, 1.5F}, 2, backdrop},
        }));
        CAPTURE(rule, field.x, field.y, width);
        const auto harness = checked(Compute_harness::open(RASM_TEST_METALLIB));
        const std::array primitive{
            rasm_vector_primitive{.bounds = {}, .fill_color = {1, 0, 0, 0.5F}, .stroke_color = {0, 1, 0, 0.5F}, .point_offset = 0, .point_count = 0, .stroke_width = width, .fill_rule = rule}};
        const auto output = buffer_for(harness, std::array{Pixel{-1, -1, -1, -1}});
        const std::array bindings{Buffer_binding{.index = 0, .buffer = buffer_for(harness, primitive)},
                                  Buffer_binding{.index = 1, .buffer = buffer_for(harness, std::array{field})},
                                  Buffer_binding{.index = 2, .buffer = buffer_for(harness, std::array{backdrop})},
                                  Buffer_binding{.index = 3, .buffer = output}};
        REQUIRE_THAT(harness.dispatch("vector_composite_probe", MTLSizeMake(1, 1, 1), bindings), ExpectedValue());
        assert_pixels(checked(harness.read<Pixel>(output)), std::array<Pixel, 1>{expected}, half_tolerance);
    }
}

TEST_CASE("Compute resolve rasterizes a twice-traced rectangle according to the fill rule", "[gpu][vector]") {
    @autoreleasepool {
        const auto rule = GENERATE(rasm_vector_fill_rule_non_zero, rasm_vector_fill_rule_even_odd);
        CAPTURE(rule);
        const auto harness = checked(Compute_harness::open(RASM_TEST_METALLIB));
        constexpr std::uint32_t width = 7;
        constexpr std::uint32_t height = 5;
        const std::array<simd_float2, 17> points{{{1, 1}, {3, 1}, {5, 1}, {5, 2.5F}, {5, 4}, {3, 4}, {1, 4}, {1, 2.5F}, {1, 1}, {3, 1}, {5, 1}, {5, 2.5F}, {5, 4}, {3, 4}, {1, 4}, {1, 2.5F}, {1, 1}}};
        const std::array primitives{
            rasm_vector_primitive{.bounds = {1, 1, 4, 3}, .fill_color = {1, 0, 0, 0.5F}, .stroke_color = {}, .point_offset = 0, .point_count = points.size(), .stroke_width = 0, .fill_rule = rule}};
        const std::array uniforms{rasm_vector_tile_uniforms{
            .background_color = {0, 0, 1, 0.25F}, .viewport_width = width, .viewport_height = height, .tile_size = 4, .primitive_count = static_cast<std::uint32_t>(primitives.size())}};
        const std::array bindings{Buffer_binding{.index = 0, .buffer = buffer_for(harness, uniforms)},
                                  Buffer_binding{.index = 1, .buffer = buffer_for(harness, primitives)},
                                  Buffer_binding{.index = 2, .buffer = buffer_for(harness, points)}};
        const auto pixels = texture_pass(harness, "vector_resolve_compute", MTLSizeMake(width, height, 1), bindings);
        const auto expected = std::views::iota(0U, width * height)
                              | std::views::transform([=](std::uint32_t index) {
                                    return rule == rasm_vector_fill_rule_non_zero && index % width >= 1U && index % width < 5U && index / width >= 1U && index / width < 4U ? red_over_blue : backdrop;
                                })
                              | std::ranges::to<std::vector>();
        assert_pixels(pixels, expected, half_tolerance);
    }
}

TEST_CASE("Compute resolve applies nonzero and even-odd fill to self-intersecting pentagram and figure-eight", "[gpu][vector]") {
    @autoreleasepool {
        using Point = std::array<float, 2>;
        using Landmark = std::tuple<int, int, int>;
        const auto [vertices, landmarks] = GENERATE(table<std::vector<Point>, std::array<Landmark, 3>>({
            {{{0, 5}, {-3, -4}, {5, 2}, {-5, 2}, {3, -4}}, {Landmark{0, 0, 2}, Landmark{0, 3, 1}, Landmark{0, 6, 0}}},
            {{{-2, -2}, {2, 2}, {-2, 2}, {2, -2}}, {Landmark{0, -1, 1}, Landmark{0, 1, 1}, Landmark{0, 4, 0}}},
        }));
        const auto rule = GENERATE(rasm_vector_fill_rule_non_zero, rasm_vector_fill_rule_even_odd);
        CAPTURE(vertices, rule);
        constexpr std::uint32_t side = 13;
        constexpr int center = int(side / 2);
        constexpr float offset = float(center) + 0.5F;
        const auto placed = [](Point p) static { return simd_float2{p[0] + offset, p[1] + offset}; };
        auto points = std::views::iota(0UZ, vertices.size())
                      | std::views::transform([&](std::size_t i) {
                            const auto a = placed(vertices[i]);
                            const auto b = placed(vertices[(i + 1) % vertices.size()]);
                            return std::array{a, (a + b) / 2.0F};
                        })
                      | std::views::join
                      | std::ranges::to<std::vector>();
        points.push_back(placed(vertices.front()));
        const auto x = std::ranges::minmax(vertices | std::views::transform([](Point p) static { return p[0]; }));
        const auto y = std::ranges::minmax(vertices | std::views::transform([](Point p) static { return p[1]; }));
        const std::array primitives{rasm_vector_primitive{.bounds = {x.min + offset, y.min + offset, x.max - x.min, y.max - y.min},
                                                          .fill_color = {1, 0, 0, 0.5F},
                                                          .stroke_color = {},
                                                          .point_offset = 0,
                                                          .point_count = static_cast<std::uint32_t>(points.size()),
                                                          .stroke_width = 0,
                                                          .fill_rule = rule}};
        const std::array uniforms{rasm_vector_tile_uniforms{.background_color = {0, 0, 1, 0.25F}, .viewport_width = side, .viewport_height = side, .tile_size = 4, .primitive_count = 1}};
        const auto harness = checked(Compute_harness::open(RASM_TEST_METALLIB));
        const std::array bindings{Buffer_binding{.index = 0, .buffer = buffer_for(harness, uniforms)},
                                  Buffer_binding{.index = 1, .buffer = buffer_for(harness, primitives)},
                                  Buffer_binding{.index = 2, .buffer = buffer_for(harness, points)}};
        const auto pixels = texture_pass(harness, "vector_resolve_compute", MTLSizeMake(side, side, 1), bindings);
        REQUIRE(pixels.size() == side * side);
        std::ranges::for_each(landmarks, [&](const auto& landmark) {
            const auto [column, row, winding] = landmark;
            CAPTURE(column, row, winding);
            const auto index = std::size_t(row + center) * side + std::size_t(column + center);
            const bool covered = rule == rasm_vector_fill_rule_non_zero ? winding != 0 : winding % 2 != 0;
            CHECK_THAT(pixels[index], ApproxVec(covered ? red_over_blue : backdrop, half_tolerance, 0.0));
        });
    }
}

TEST_CASE("Compute resolve rasterizes a curved quadratic Bezier lens against its parabolic interior", "[gpu][vector]") {
    @autoreleasepool {
        constexpr std::uint32_t width = 16;
        constexpr std::uint32_t height = 16;
        const std::array<simd_float2, 5> points{{{2.0F, 8.0F}, {8.0F, -2.0F}, {14.0F, 8.0F}, {8.0F, 18.0F}, {2.0F, 8.0F}}};
        const std::array primitives{rasm_vector_primitive{.bounds = {2.0F, 3.0F, 12.0F, 10.0F},
                                                          .fill_color = {1, 0, 0, 0.5F},
                                                          .stroke_color = {},
                                                          .point_offset = 0,
                                                          .point_count = points.size(),
                                                          .stroke_width = 0,
                                                          .fill_rule = rasm_vector_fill_rule_non_zero}};
        const std::array uniforms{rasm_vector_tile_uniforms{.background_color = {0, 0, 1, 0.25F}, .viewport_width = width, .viewport_height = height, .tile_size = 8, .primitive_count = 1}};
        const auto harness = checked(Compute_harness::open(RASM_TEST_METALLIB));
        const std::array bindings{Buffer_binding{.index = 0, .buffer = buffer_for(harness, uniforms)},
                                  Buffer_binding{.index = 1, .buffer = buffer_for(harness, primitives)},
                                  Buffer_binding{.index = 2, .buffer = buffer_for(harness, points)}};
        const auto pixels = texture_pass(harness, "vector_resolve_compute", MTLSizeMake(width, height, 1), bindings);
        const auto landmarks =
            std::array{std::tuple{8U, 8U, true}, std::tuple{8U, 4U, true}, std::tuple{8U, 11U, true}, std::tuple{8U, 1U, false}, std::tuple{8U, 14U, false}, std::tuple{3U, 4U, false}};
        for (const auto [col, row, inside] : landmarks) {
            const double x = double(col) + 0.5;
            const double y = double(row) + 0.5;
            const double u = (x - 8.0) / 6.0;
            const double half_height = 5.0 * (1.0 - u * u);
            REQUIRE((std::abs(y - 8.0) < half_height) == inside);
            CAPTURE(col, row, inside);
            CHECK_THAT(pixels[row * width + col], ApproxVec(inside ? red_over_blue : backdrop, half_tolerance, 0.0));
        }
    }
}

TEST_CASE("Spans selects inclusive hue and luminance intervals across wrap seams and direction", "[gpu][analysis]") {
    @autoreleasepool {
        const auto [axis, low, high, descending, expected] = GENERATE(table<packed_float3, float, float, std::uint32_t, std::array<Pixel, 5>>({
            {{1, 0, 0}, 0.9F, 0.1F, 0U, {{{1.0F / 24, 1, 1, 0}, {23.0F / 24, 1, 0, 0}, {0.5F, 0, 1, 0}, {1.0F / 6, 0, 1, 0}, {0, 0, 0, 0}}}},
            {{1, 0, 0}, 0.9F, 0.1F, 1U, {{{-1.0F / 24, 1, 0, 0}, {-23.0F / 24, 1, 1, 0}, {-0.5F, 0, 0, 0}, {-1.0F / 6, 0, 0, 0}, {0, 0, 0, 0}}}},
            {{1, 0, 0}, 1.0F / 6, 0.5F, 0U, {{{1.0F / 24, 0, 0, 0}, {23.0F / 24, 0, 0, 0}, {0.5F, 1, 0, 0}, {1.0F / 6, 1, 0, 0}, {0, 0, 0, 0}}}},
            {{0, 0, 1}, 0.3F, 0.5F, 0U, {{{0.4375F, 1, 0, 0}, {0.4375F, 1, 0, 0}, {0.5F, 1, 0, 0}, {0.25F, 0, 0, 0}, {0, 0, 0, 0}}}},
        }));
        CAPTURE(axis.x, axis.z, low, high, descending);
        const std::array<Pixel, 5> stored{{{0.5F, 0, 0.375F, 0.5F}, {0.375F, 0, 0.5F, 0.5F}, {0, 1, 0, 1}, {1, 0, 0, 1}, {0.5F, 0, 0.5F, 0}}};
        const std::array parameters{Spans_parameters{
            .axis = axis, .style = {.saturation_scale = 1, .style = grading_style_code_video, .encoding = {}}, .luminance = {0.25F, 0.5F, 0.25F}, .low = low, .high = high, .descending = descending}};
        const auto harness = checked(Compute_harness::open(RASM_TEST_METALLIB));
        const std::array bindings{Buffer_binding{.index = 0, .buffer = buffer_for(harness, parameters)}};
        assert_pixels(texture_pass(harness, "spans", MTLSizeMake(stored.size(), 1, 1), bindings, stored), expected, float_tolerance);
    }
}

TEST_CASE("Normal scores invert signed Gaussian tails independently in each channel", "[gpu][analysis]") {
    @autoreleasepool {
        const std::array<Pixel, 3> tails{{{0.5F, -0.25F, 0.01F, -0.001F}, {-0.5F, 0.25F, -0.01F, 0.001F}, {1e-6F, -1e-6F, 0.1F, -0.4F}}};
        const auto harness = checked(Compute_harness::open(RASM_TEST_METALLIB));
        const auto pixels = texture_pass(harness, "normal_scores", MTLSizeMake(tails.size(), 1, 1), {}, tails);
        REQUIRE(pixels.size() == tails.size());
        const auto quantile = [](float tail) {
            const auto [first, last] = std::ranges::fold_left(std::views::iota(0, 56), std::pair{0.0, 10.0}, [probability = std::abs(static_cast<double>(tail))](auto bounds, int) {
                const auto [lo, hi] = bounds;
                const double mid = (lo + hi) / 2;
                return std::erfc(mid / std::sqrt(2.0)) / 2 > probability ? std::pair{mid, hi} : std::pair{lo, mid};
            });
            return std::copysign((first + last) / 2, static_cast<double>(tail));
        };
        std::ranges::for_each(std::views::zip(pixels, tails), [&](const auto& row) {
            const auto& [actual, source] = row;
            CAPTURE(source);
            CHECK_THAT(actual, ApproxVec(source | std::views::transform(quantile), 0.0002, 0.0));
        });
    }
}

}
