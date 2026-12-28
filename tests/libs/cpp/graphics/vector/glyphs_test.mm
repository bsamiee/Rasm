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

#include "graphics/vector/drawing.hpp"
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
using test::vector::cubic_at;
using test::vector::Drawing;
using test::vector::Outline;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::uint32_t side = 48;
constexpr double letter_size = 34;

// --- [TYPES] ---------------------------------------------------------------------------

struct Letter {
    std::vector<vector_curve> curves;
    std::vector<vector_contour> contours;

    static auto of(const Outline& outline) -> Letter {
        Drawing drawing{side, side};
        drawing.path(outline);
        const auto paths = drawing.stated().paths;
        const auto counts = vector_paths_outline(paths, nullptr, nullptr, nullptr);
        Letter made{.curves = std::vector<vector_curve>(counts.curve_count), .contours = std::vector<vector_contour>(counts.contour_count)};
        vector_paths_outline(paths, made.curves.data(), made.contours.data(), nullptr);
        return made;
    }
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

auto letter_d() -> Outline {
    return {
        .verbs =
            {vector_verb_move,
                vector_verb_line,
                vector_verb_cubic,
                vector_verb_cubic,
                vector_verb_line,
                vector_verb_close,
                vector_verb_move,
                vector_verb_line,
                vector_verb_line,
                vector_verb_cubic,
                vector_verb_cubic,
                vector_verb_close},
        .points = {
            {0.1, 0},
            {0.5, 0},
            {0.85, 0},
            {0.95, 0.2},
            {0.95, 0.5},
            {0.95, 0.8},
            {0.85, 1},
            {0.5, 1},
            {0.1, 1},
            {0.3, 0.2},
            {0.3, 0.8},
            {0.5, 0.8},
            {0.7, 0.8},
            {0.75, 0.7},
            {0.75, 0.5},
            {0.75, 0.3},
            {0.7, 0.2},
            {0.5, 0.2}
        }
    };
}

auto glyph_at(const Placement& placement) -> vector_glyph { return {.transform = placement.clip(), .color = {1, 1, 1, 1}, .shown = 1}; }

// --- [OPERATIONS] ----------------------------------------------------------------------

auto set_of(const Letter& letter) -> std::vector<std::uint32_t> {
    const auto count = static_cast<std::uint32_t>(letter.contours.size());
    const auto write = [&](void* storage, std::size_t size) { return vector_glyph_set_write(letter.curves.data(), letter.contours.data(), &count, 1U, 1e-4F, storage, size); };
    std::vector<std::uint32_t> held(write(nullptr, 0UZ) / sizeof(std::uint32_t));
    REQUIRE(write(held.data(), held.size() * sizeof(std::uint32_t)) == held.size() * sizeof(std::uint32_t));
    return held;
}

auto drawn(const Outline& letter, const vector_glyph& glyph, std::span<const vector_glyph_picture> pictures = {}, std::span<const std::array<_Float16, 4>> texels = {})
    -> std::vector<std::array<float, 4>> {
    return with_image(side, side, [&](const Image& image) {
        const auto rows = [&](const auto& held) { return held.empty() ? image.uniform(std::array<std::uint32_t, 8>{}) : checked(image.gpu.upload(held)); };
        const std::vector<test::metal::Buffer_binding> shared{
            {.index = 0, .buffer = image.uniform(glyph)}, {.index = 1, .buffer = checked(image.gpu.upload(set_of(Letter::of(letter))))}, {.index = 2, .buffer = rows(pictures)}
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

auto areas(const Letter& letter, const Placement& placement) -> std::vector<double> {
    constexpr int lanes = 64;
    constexpr int steps = 256;
    std::vector<double> sums(std::size_t{side} * side);
    const auto swept = [&](simd_double2 start, simd_double2 end) {
        const auto lane_at = [](double y) static { return static_cast<int>(std::clamp(std::ceil(y * lanes - 0.5), 0.0, double{side} * lanes)); };
        std::ranges::for_each(std::views::iota(lane_at(std::min(start.y, end.y)), lane_at(std::max(start.y, end.y))), [&](int lane) {
            const double x = std::lerp(start.x, end.x, ((lane + 0.5) / lanes - start.y) / (end.y - start.y));
            std::ranges::for_each(std::views::indices(side),
                [&](std::uint32_t column) { sums[std::size_t{side} * static_cast<std::size_t>(lane / lanes) + column] += (end.y > start.y ? 1 : -1) * std::clamp(column + 1 - x, 0.0, 1.0) / lanes; });
        });
    };
    std::ranges::for_each(letter.curves, [&](const vector_curve& curve) {
        const std::array controls{
            simd_double(simd_float2(curve.start)), simd_double(simd_float2(curve.start_control)), simd_double(simd_float2(curve.end_control)), simd_double(simd_float2(curve.end))
        };
        const auto place = [&](int step) { return placement.point(cubic_at(controls, static_cast<double>(step) / steps)); };
        std::ranges::for_each(std::views::indices(steps), [&](int step) { swept(place(step), place(step + 1)); });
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
    const auto degrees = GENERATE(0.0, 30.0, 200.0);
    const auto lean = GENERATE(0.0, 0.4);
    CAPTURE(degrees, lean);
    const auto letter = letter_d();
    const auto placement = Placement::turned(degrees, lean);
    const auto expected = areas(Letter::of(letter), placement);
    REQUIRE(std::ranges::max(expected) > 0.99);
    CHECK_THAT(opacity(drawn(letter, glyph_at(placement))), Catch::Matchers::RangeEquals(expected, Tolerance{.absolute = lean > 0 ? 0.015 : 0.006}));
}

TEST_CASE("A letter seen edge on or from behind the view draws nothing", "[gpu][vector]") {
    const auto placement = GENERATE(Placement{simd_matrix(simd_double3{30, 0, 0}, simd_double3{0, 0, 0}, simd_double3{9, 24, 1})},
        Placement{simd_matrix(simd_double3{30, 0, 0}, simd_double3{0, -30, 0}, simd_double3{-9, -9, -1})});
    CHECK(std::ranges::max(opacity(drawn(letter_d(), glyph_at(placement)))) == 0);
}

TEST_CASE("A heavier letter grows by its weight in pixels on every side", "[gpu][vector]") {
    const auto weight = GENERATE(0.5F, 3.0F);
    CAPTURE(weight);
    auto glyph = glyph_at(Placement::flat(20, simd_double2{14, 34}));
    glyph.weight = weight;
    const auto pixels = opacity(drawn(Outline::rectangle(0, 0, 1, 1), glyph));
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
    const auto pixels = drawn(Outline::rectangle(0, 0, 1, 1), glyph);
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
    const auto pixels = drawn(Outline{}, glyph, std::array{vector_glyph_picture{.bounds = {0, 0, across, down}, .width = across, .height = down, .first_texel = 0U}}, texels);
    const auto found =
        std::views::indices(across * down) | std::views::transform([&](std::uint32_t texel) { return static_cast<double>(pixels[side * (17 + texel / across) + 10 + texel % across][0]); });
    const auto expected = std::views::indices(across * down) | std::views::transform([](std::uint32_t texel) static { return texel / 16.0; });
    CHECK_THAT(found, Catch::Matchers::RangeEquals(expected, Tolerance{.absolute = 1e-4}));
}

TEST_CASE("An atlas measures each outline in its own tile, however many edges it has, and its middle channel keeps a corner sharp", "[gpu][vector]") {
    constexpr std::uint32_t tile = 48;
    constexpr int edges = 4'000;
    constexpr double reach = 6;
    constexpr double radius = 17;
    const std::array<simd_double2, 4> corners{{{8, 10}, {24, 10}, {24, 20}, {8, 20}}};
    const auto rim = std::views::indices(edges) | std::views::transform([](int edge) static {
        const double angle = 2 * std::numbers::pi * edge / edges;
        return tile / 2.0 + radius * simd_double2{std::cos(angle), std::sin(angle)};
    }) | std::ranges::to<std::vector>();
    const std::array outlines{arcs_of(corners, [](std::size_t edge) static { return edge % 2UZ == 0UZ ? 0b011U : 0b110U; }), arcs_of(rim, [](std::size_t) static { return 0b111U; })};
    const auto pixels = measured(outlines, tile, static_cast<float>(reach));
    std::ranges::for_each(std::views::indices(tile * tile), [&](std::uint32_t pixel) {
        const auto row = pixel / tile;
        const auto column = pixel % tile;
        const simd_double2 point{column + 0.5, tile - 0.5 - row};
        const simd_double2 beyond = simd_max(corners[0] - point, point - corners[2]);
        const auto& [red, green, blue, whole] = pixels[2U * tile * row + column];
        const auto middle = std::max(std::min(red, green), std::min(std::max(red, green), blue));
        const auto near = [&](float found, double distance) { return std::abs(static_cast<double>(found) - std::clamp(distance, -reach, reach)) < 2e-3; };
        CAPTURE(point.x, point.y);
        CHECK(near(whole, simd_length(simd_max(beyond, simd_double2{0, 0})) + std::min(simd_reduce_max(beyond), 0.0)));
        CHECK(near(middle, simd_reduce_max(beyond)));
        CHECK(near(pixels[2U * tile * row + tile + column][3], simd_distance(point, simd_double2{tile / 2.0, tile / 2.0}) - radius));
    });
}

}
