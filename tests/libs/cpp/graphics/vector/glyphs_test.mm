#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#import <Metal/Metal.h>
#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>
#include <simd/simd.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <numbers>
#include <ranges>
#include <span>
#include <vector>

#include "graphics/vector/glyphs.h"
#include "graphics/vector/nearest.h"
#include "graphics/vector/paths.h"
#include "metal/image.hpp"
#include "testing/tolerance.hpp"

namespace {

using imaging::Image;
using imaging::with_image;
using test::Tolerance;
using test::metal::checked;
using test::metal::Step;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::uint32_t side = 48;
constexpr double letter_size = 34;

// --- [TYPES] ---------------------------------------------------------------------------

struct Contour {
    std::vector<vector_curve> curves;
};

struct Letter {
    std::vector<Contour> contours;
};

struct Placement {
    simd_double3x3 matrix;

    static auto turned(double degrees, double lean) -> Placement {
        const double angle = degrees * std::numbers::pi / 180;
        const double across = letter_size * std::cos(angle);
        const double up = letter_size * std::sin(angle);
        constexpr double middle = side / 2.0;
        const simd_double3 x{across, -up, 0};
        const simd_double3 y{middle * lean - up, middle * lean - across, lean};
        return {simd_matrix(x, y, simd_double3{middle, middle, 1} - 0.5 * (x + y))};
    }

    static auto flat(double scale, simd_double2 corner) -> Placement { return {simd_matrix(simd_double3{scale, 0, 0}, simd_double3{0, -scale, 0}, simd_double3{corner.x, corner.y, 1})}; }

    auto point(simd_double2 at) const -> simd_double2 {
        const simd_double3 placed = simd_mul(matrix, simd_make_double3(at, 1));
        return placed.xy / placed.z;
    }

    auto clip() const -> metal_packed_float4x4 {
        const auto row = [](simd_double3 column) static {
            return packed_float4{static_cast<float>(2 * column.x / side - column.z), static_cast<float>(column.z - 2 * column.y / side), 0, static_cast<float>(column.z)};
        };
        return {.rows = {row(matrix.columns[0]), row(matrix.columns[1]), packed_float4{0, 0, 1, 0}, row(matrix.columns[2])}};
    }
};

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr auto at = [](double x, double y) static { return simd_float2{static_cast<float>(x), static_cast<float>(y)}; };

auto polygon(std::span<const simd_float2> corners) -> Contour {
    return {std::views::indices(corners.size()) | std::views::transform([&](std::size_t corner) {
        return vector_line(corners[corner], corners[(corner + 1UZ) % corners.size()]);
    }) | std::ranges::to<std::vector>()};
}

auto rectangle(simd_float2 low, simd_float2 high) -> Contour { return polygon(std::array{low, at(high.x, low.y), high, at(low.x, high.y)}); }

auto square() -> Letter { return {.contours = {rectangle(at(0, 0), at(1, 1))}}; }

auto letter_d() -> Letter {
    return {
        {Contour{
             {vector_line(at(0.1, 0), at(0.5, 0)),
                 vector_cubic(at(0.5, 0), at(0.85, 0), at(0.95, 0.2), at(0.95, 0.5)),
                 vector_cubic(at(0.95, 0.5), at(0.95, 0.8), at(0.85, 1), at(0.5, 1)),
                 vector_line(at(0.5, 1), at(0.1, 1))}
         },
            Contour{
                {vector_line(at(0.3, 0.2), at(0.3, 0.8)),
                    vector_line(at(0.3, 0.8), at(0.5, 0.8)),
                    vector_cubic(at(0.5, 0.8), at(0.7, 0.8), at(0.75, 0.7), at(0.75, 0.5)),
                    vector_cubic(at(0.75, 0.5), at(0.75, 0.3), at(0.7, 0.2), at(0.5, 0.2))}
            }}
    };
}

auto glyph_at(const Placement& placement) -> vector_glyph {
    return {.transform = placement.clip(), .color = {1, 1, 1, 1}, .outline = 0U, .picture = 0U, .weight = 0, .shown = 1, .grain = 0, .softness = 0, .shift = {0, 0}, .blur = {0, 0}};
}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto set_of(std::span<const Letter> letters) -> std::vector<std::uint32_t> {
    std::vector<vector_curve> curves;
    std::vector<vector_contour> contours;
    std::ranges::for_each(letters | std::views::transform(&Letter::contours) | std::views::join, [&](const Contour& contour) {
        contours.push_back({.first_curve = static_cast<std::uint32_t>(curves.size()), .curve_count = static_cast<std::uint32_t>(contour.curves.size()), .closed = 1U});
        curves.append_range(contour.curves);
    });
    const auto counts = letters | std::views::transform([](const Letter& letter) static { return static_cast<std::uint32_t>(letter.contours.size()); }) | std::ranges::to<std::vector>();
    const auto write = [&](vector_glyph_set* set, std::size_t size) {
        return vector_glyph_set_write(curves.data(), contours.data(), counts.data(), static_cast<std::uint32_t>(counts.size()), 1e-4F, set, size);
    };
    std::vector<std::uint32_t> held(write(nullptr, 0UZ) / sizeof(std::uint32_t));
    REQUIRE(write(reinterpret_cast<vector_glyph_set*>(held.data()), held.size() * sizeof(std::uint32_t)) == held.size() * sizeof(std::uint32_t));
    return held;
}

auto drawn(const Letter& letter, const vector_glyph& glyph, std::span<const vector_glyph_picture> pictures = {}, std::span<const std::array<_Float16, 4>> texels = {})
    -> std::vector<std::array<float, 4>> {
    return with_image(side, side, [&](const Image& image) {
        const auto rows = [&](const auto& held) { return held.empty() ? image.uniform(std::array<std::uint32_t, 8>{}) : checked(image.gpu.upload(held)); };
        const std::vector<test::metal::Buffer_binding> shared{
            {.index = 0, .buffer = image.uniform(glyph)}, {.index = 1, .buffer = checked(image.gpu.upload(set_of(std::array{letter})))}, {.index = 2, .buffer = rows(pictures)}
        };
        const auto with = [&](id<MTLBuffer> _Nonnull own) {
            auto held = shared;
            held.push_back({.index = 3, .buffer = own});
            return held;
        };
        const auto target = checked(image.gpu.texture(image.extent, MTLPixelFormatRGBA32Float, MTLTextureUsageRenderTarget));
        return image.read(target,
            std::array{Step{test::metal::Render_pass{
                .colors = {{.texture = target}},
                .draws = {
                    {.vertex_entry = "vector_glyph_vertex",
                        .fragment_entry = "vector_glyph_fragment",
                        .vertex_buffers = with(image.uniform(std::array{static_cast<float>(side), static_cast<float>(side)})),
                        .fragment_buffers = with(rows(texels)),
                        .primitive = MTLPrimitiveTypeTriangleStrip,
                        .vertex_count = 4U}
                }
            }}});
    });
}

auto opacity(const std::vector<std::array<float, 4>>& pixels) -> std::vector<double> {
    return pixels | std::views::transform([](const std::array<float, 4>& pixel) static { return static_cast<double>(pixel[3]); }) | std::ranges::to<std::vector>();
}

auto flattened(const Contour& contour) -> std::vector<simd_double2> {
    constexpr int steps = 256;
    return contour.curves
           | std::views::transform([](const vector_curve& curve) static {
                 return std::views::indices(steps) | std::views::transform([curve](int step) {
                     const double t = static_cast<double>(step) / steps;
                     const double left = 1 - t;
                     const auto point = [](const packed_float2& held) static { return simd_double2{held.x, held.y}; };
                     return left * left * left * point(curve.start) + 3 * left * left * t * point(curve.start_control) + 3 * left * t * t * point(curve.end_control) + t * t * t * point(curve.end);
                 });
             })
           | std::views::join
           | std::ranges::to<std::vector>();
}

auto areas(const Letter& letter, const Placement& placement) -> std::vector<double> {
    constexpr int lanes = 64;
    std::vector<double> sums(std::size_t{side} * side);
    std::ranges::for_each(letter.contours, [&](const Contour& contour) {
        auto line = flattened(contour);
        line.push_back(simd_double2{contour.curves.back().end.x, contour.curves.back().end.y});
        line.push_back(line.front());
        const auto placed = line | std::views::transform([&](simd_double2 point) { return placement.point(point); }) | std::ranges::to<std::vector>();
        std::ranges::for_each(placed | std::views::adjacent<2>, [&](const auto& ends) {
            const auto [start, end] = ends;
            const auto lane_at = [](double y) static { return static_cast<int>(std::clamp(std::ceil(y * lanes - 0.5), 0.0, double{side} * lanes)); };
            const auto first = lane_at(std::min(start.y, end.y));
            const auto last = lane_at(std::max(start.y, end.y));
            std::ranges::for_each(std::views::iota(first, last), [&](int lane) {
                const double x = std::lerp(start.x, end.x, ((lane + 0.5) / lanes - start.y) / (end.y - start.y));
                std::ranges::for_each(std::views::indices(side), [&](std::uint32_t column) {
                    sums[std::size_t{side} * static_cast<std::size_t>(lane / lanes) + column] += (end.y > start.y ? 1 : -1) * std::clamp(column + 1 - x, 0.0, 1.0) / lanes;
                });
            });
        });
    });
    return sums | std::views::transform([](double sum) static { return std::abs(sum); }) | std::ranges::to<std::vector>();
}

auto measured(std::span<const std::vector<vector_arc>> outlines, std::uint32_t tile, float reach) -> std::vector<std::array<float, 4>> {
    const auto count = static_cast<std::uint32_t>(outlines.size());
    std::vector<std::uint32_t> trees;
    std::vector<std::uint32_t> offsets;
    std::ranges::for_each(outlines, [&](const std::vector<vector_arc>& arcs) {
        const auto arc_count = static_cast<std::uint32_t>(arcs.size());
        std::vector<std::uint32_t> tree(vector_outline_tree_size(arcs.data(), arc_count) / sizeof(std::uint32_t));
        vector_outline_tree_write(arcs.data(), arc_count, reinterpret_cast<field_tree*>(tree.data()));
        offsets.push_back(static_cast<std::uint32_t>(trees.size() * sizeof(std::uint32_t)));
        trees.append_range(tree);
    });
    return with_image(std::size_t{tile} * count, tile, [&](const Image& image) {
        const auto target = checked(image.gpu.texture(image.extent, MTLPixelFormatRGBA32Float, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite));
        return image.read(target,
            std::array{Step{test::metal::Dispatch{
                .entry = "vector_multichannel_distance",
                .grid = MTLSizeMake(tile, tile, count),
                .buffers =
                    {{.index = 0, .buffer = checked(image.gpu.upload(trees))},
                        {.index = 1, .buffer = checked(image.gpu.upload(offsets))},
                        {.index = 2, .buffer = image.uniform(vector_distance_atlas{.tile = {tile, tile}, .columns = count, .reach = reach})}},
                .textures = {{.index = 0, .texture = target}}
            }}});
    });
}

auto arcs_of(std::span<const simd_double2> corners, auto channels) -> std::vector<vector_arc> {
    return std::views::indices(corners.size()) | std::views::transform([&](std::size_t corner) {
        const simd_float2 start = simd_float(corners[corner]);
        const simd_float2 end = simd_float(corners[(corner + 1UZ) % corners.size()]);
        return vector_arc{.start = start, .control = 0.5F * (start + end), .end = end, .placed = channels(corner)};
    }) | std::ranges::to<std::vector>();
}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A letter covers the area dense samples of its outline give at any turn and lean", "[gpu][vector]") {
    const auto degrees = GENERATE(0.0, 30.0, 90.0, 200.0);
    const auto lean = GENERATE(0.0, 0.4);
    CAPTURE(degrees, lean);
    const auto letter = letter_d();
    const auto placement = Placement::turned(degrees, lean);
    const auto expected = areas(letter, placement);
    REQUIRE(std::ranges::max(expected) > 0.99);
    CHECK_THAT(opacity(drawn(letter, glyph_at(placement))), Catch::Matchers::RangeEquals(expected, Tolerance{.absolute = lean > 0 ? 0.015 : 0.006}));
}

TEST_CASE("A letter seen edge on or from behind the view draws nothing", "[gpu][vector]") {
    const auto placement = GENERATE(Placement{simd_matrix(simd_double3{30, 0, 0}, simd_double3{0, 0, 0}, simd_double3{9, 24, 1})},
        Placement{simd_matrix(simd_double3{30, 0, 0}, simd_double3{0, -30, 0}, simd_double3{-9, -9, -1})});
    CHECK(std::ranges::max(opacity(drawn(letter_d(), glyph_at(placement)))) == 0);
}

TEST_CASE("A heavier letter grows by its weight in pixels on every side", "[gpu][vector]") {
    const auto weight = GENERATE(0.5F, 1.5F, 3.0F);
    CAPTURE(weight);
    auto glyph = glyph_at(Placement::flat(20, simd_double2{14, 34}));
    glyph.weight = weight;
    const auto pixels = opacity(drawn(square(), glyph));
    const auto row = pixels | std::views::drop(24 * side) | std::views::take(side);
    const auto column = pixels | std::views::drop(24) | std::views::stride(side);
    const auto expected = std::views::indices(side) | std::views::transform([&](std::uint32_t pixel) {
        const double grown = static_cast<double>(weight);
        return std::max(0.0, std::min(pixel + 1.0, 34 + grown) - std::max(static_cast<double>(pixel), 14 - grown));
    });
    CHECK_THAT(row, Catch::Matchers::RangeEquals(expected, Tolerance{.absolute = 1e-4}));
    CHECK_THAT(column, Catch::Matchers::RangeEquals(expected, Tolerance{.absolute = 1e-4}));
}

TEST_CASE("A moving letter stands aside by its shift and spreads along its motion alone", "[gpu][vector]") {
    auto glyph = glyph_at(Placement::flat(20, simd_double2{14, 34}));
    glyph.color = {1, 0.5F, 0.25F, 0.5F};
    glyph.shift = {3, 0};
    glyph.blur = {2, 0};
    const auto pixels = drawn(square(), glyph);
    const auto expected = std::views::indices(side * side) | std::views::transform([](std::uint32_t pixel) static {
        const double middle = pixel % side + 0.5;
        const auto row = pixel / side;
        const double covered = row >= 14 && row < 34 ? std::max(0.0, std::min(middle + 2.5, 37.0) - std::max(middle - 2.5, 17.0)) / 5 : 0.0;
        return std::array{0.5 * covered, 0.25 * covered, 0.125 * covered, 0.5 * covered};
    }) | std::ranges::to<std::vector>();
    CHECK_THAT(pixels | std::views::join, Catch::Matchers::RangeEquals(expected | std::views::join, Tolerance{.absolute = 1e-4}));
}

TEST_CASE("A letter that is a picture shows its texels from the top row down", "[gpu][vector]") {
    constexpr std::uint32_t across = 4;
    constexpr std::uint32_t down = 3;
    const auto texels = std::views::indices(across * down) | std::views::transform([](std::uint32_t texel) static {
        return std::array{static_cast<_Float16>(static_cast<float>(texel) / 16), static_cast<_Float16>(0.25F), static_cast<_Float16>(0.5F), static_cast<_Float16>(1.0F)};
    }) | std::ranges::to<std::vector>();
    auto glyph = glyph_at(Placement::flat(1, simd_double2{10, 20}));
    glyph.outline = vector_none;
    const auto pixels = drawn(Letter{}, glyph, std::array{vector_glyph_picture{.bounds = {0, 0, across, down}, .width = across, .height = down, .first_texel = 0U}}, texels);
    const auto found =
        std::views::indices(across * down) | std::views::transform([&](std::uint32_t texel) { return static_cast<double>(pixels[side * (17 + texel / across) + 10 + texel % across][0]); });
    const auto expected = std::views::indices(across * down) | std::views::transform([](std::uint32_t texel) static { return texel / 16.0; });
    CHECK_THAT(found, Catch::Matchers::RangeEquals(expected, Tolerance{.absolute = 1e-4}));
}

TEST_CASE("The middle channel of a distance atlas keeps a corner sharp where the true distance rounds it", "[gpu][vector]") {
    constexpr std::uint32_t tile = 32;
    const std::array<simd_double2, 4> corners{{{8, 10}, {24, 10}, {24, 20}, {8, 20}}};
    const auto pixels = measured(std::array{arcs_of(corners, [](std::size_t edge) static { return edge % 2UZ == 0UZ ? 0b011U : 0b110U; })}, tile, 6);
    std::ranges::for_each(std::views::indices(tile * tile), [&](std::uint32_t pixel) {
        const simd_double2 point{pixel % tile + 0.5, tile - 0.5 - pixel / tile};
        const simd_double2 beyond = simd_max(corners[0] - point, point - corners[2]);
        const auto exact = simd_length(simd_max(beyond, simd_double2{0, 0})) + std::min(std::max(beyond.x, beyond.y), 0.0);
        const auto sharp = std::max(beyond.x, beyond.y);
        const auto& [red, green, blue, whole] = pixels[pixel];
        const auto middle = static_cast<double>(std::max(std::min(red, green), std::min(std::max(red, green), blue)));
        CAPTURE(point.x, point.y);
        CHECK(Tolerance{.absolute = 2e-3}(static_cast<double>(whole), std::clamp(exact, -6.0, 6.0)));
        CHECK(Tolerance{.absolute = 2e-3}(middle, std::clamp(sharp, -6.0, 6.0)));
    });
}

TEST_CASE("An atlas measures outlines of thousands of edges, each in its own tile", "[gpu][vector]") {
    constexpr std::uint32_t tile = 48;
    constexpr int edges = 4'000;
    const std::array radii{9.0, 17.0};
    const auto outlines = radii | std::views::transform([](double radius) static {
        const auto corners = std::views::indices(edges) | std::views::transform([radius](int edge) {
            const double angle = 2 * std::numbers::pi * edge / edges;
            return simd_double2{tile / 2.0 + radius * std::cos(angle), tile / 2.0 + radius * std::sin(angle)};
        }) | std::ranges::to<std::vector>();
        return arcs_of(corners, [](std::size_t) static { return 0b111U; });
    }) | std::ranges::to<std::vector>();
    const auto pixels = measured(outlines, tile, 5);
    const auto expected = std::views::indices(pixels.size()) | std::views::transform([&](std::size_t pixel) {
        const auto column = pixel % (2UZ * tile);
        const auto row = pixel / (2UZ * tile);
        return std::clamp(std::hypot(static_cast<double>(column % tile) + 0.5 - tile / 2.0, static_cast<double>(row) + 0.5 - tile / 2.0) - radii[column / tile], -5.0, 5.0);
    });
    CHECK_THAT(opacity(pixels), Catch::Matchers::RangeEquals(expected, Tolerance{.absolute = 2e-3}));
}

}
