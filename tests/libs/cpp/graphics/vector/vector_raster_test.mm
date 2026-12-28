#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>
#include <simd/simd.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <iterator>
#include <limits>
#include <numbers>
#include <numeric>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "graphics/shading/color/blending.h"
#include "graphics/shading/primitives.h"
#include "graphics/vector/contours.h"
#include "graphics/vector/drawings.h"
#include "graphics/vector/paints.h"
#include "graphics/vector/paths.h"
#include "graphics/vector/tiles.h"
#include "graphics/vector/windows.h"
#include "metal/compute_harness.hpp"
#include "testing/tolerance.hpp"

namespace {

using test::metal::Buffer_binding;
using test::metal::checked;
using test::metal::Compute_harness;
using test::metal::Dispatch;
using test::metal::Render_pass;
using test::metal::rgba32f_pass;
using test::metal::Step;

// --- [VALUES] --------------------------------------------------------------------------

constexpr double lattice_tolerance = 0.012;
constexpr double sampled_tolerance = 0.04;
constexpr metal_packed_float3x2 identity{.rows = {{1, 0}, {0, 1}, {0, 0}}};

// --- [TYPES] ---------------------------------------------------------------------------

enum class Pipeline : std::uint8_t { compute, render };

struct Outline {
    simd_float4 bounds;
    std::uint32_t first;
    std::uint32_t count;
};

struct Drawing {
    simd_uint2 viewport{};
    metal_packed_float3x3 scene{.c0 = {.x = 1, .y = 0, .z = 0}, .c1 = {.x = 0, .y = 1, .z = 0}, .c2 = {.x = 0, .y = 0, .z = 1}};
    std::uint32_t tile_size = 8;
    simd_float4 background{0, 0, 1, 0.25F};
    std::vector<vector_curve> curves{};
    std::vector<vector_contour> contours{};
    std::vector<vector_stroke> strokes{};
    std::vector<float> dashes{};
    std::vector<vector_width> widths{};
    std::vector<vector_shape> shapes{};
    std::vector<vector_paint> paints{};
    std::vector<vector_stop> stops{};
    std::vector<vector_mesh_point> mesh{};

    auto outline(std::span<const vector_curve> pieces, bool closed = true) -> Outline {
        const auto first = static_cast<std::uint32_t>(curves.size());
        const auto count = static_cast<std::uint32_t>(pieces.size());
        curves.append_range(pieces);
        contours.push_back({.first_curve = first, .curve_count = count, .closed = closed ? 1U : 0U});
        const auto grown = [](simd_float4 box, const vector_curve& piece) static {
            const std::array<simd_float2, 4> points{piece.start, piece.start_control, piece.end_control, piece.end};
            return std::ranges::fold_left(points, box, [](simd_float4 held, simd_float2 at) static { return simd_make_float4(simd_min(held.xy, at), simd_max(held.zw, at)); });
        };
        constexpr float limit = std::numeric_limits<float>::infinity();
        return {.bounds = std::ranges::fold_left(pieces, simd_float4{limit, limit, -limit, -limit}, grown), .first = first, .count = count};
    }

    auto paint(std::invocable<vector_paint&> auto change) -> std::uint32_t {
        auto& ink = paints.emplace_back();
        ink.frame = identity;
        ink.tint = simd_float4{1, 1, 1, 1};
        ink.across = metal_wrap_mode_code_clamp;
        ink.interpolation = vector_interpolation_encoded;
        std::invoke(change, ink);
        return static_cast<std::uint32_t>(paints.size() - 1U);
    }

    auto solid(float red, float green, float blue, float alpha) -> std::uint32_t {
        return paint([&](vector_paint& ink) { ink.tint = simd_float4{red, green, blue, alpha}; });
    }

    auto stroke(std::invocable<vector_stroke&> auto change) -> std::uint32_t {
        std::invoke(change, strokes.emplace_back());
        return static_cast<std::uint32_t>(strokes.size() - 1U);
    }

    auto draw(const Outline& path, std::uint32_t ink, Blending_mode_code mode = blending_mode_code_normal, vector_fill_rule rule = vector_fill_rule_non_zero) -> vector_shape& {
        return shapes.emplace_back(vector_shape{
            .transform = identity,
            .bounds = path.bounds,
            .first_curve = path.first,
            .curve_count = path.count,
            .stroke = vector_none,
            .paint = ink,
            .mask = vector_none,
            .over = vector_none,
            .fill_rule = rule,
            .blend_mode = static_cast<std::uint16_t>(mode),
            .drawn = 1U
        });
    }

    auto view() const -> vector_view {
        return {
            .transform = scene,
            .background = background,
            .width = viewport.x,
            .height = viewport.y,
            .tile_size = tile_size,
            .shape_count = static_cast<std::uint32_t>(shapes.size()),
            .segment_capacity = 0,
            .tolerance = 0x1p-9F,
            .dither = 0,
            .encoding = metal_display_encoding_linear_srgb
        };
    }
};

template <std::ranges::input_range Buffers>
auto numbered(const Buffers& buffers) -> std::vector<Buffer_binding> {
    return std::views::enumerate(buffers) | std::views::transform([](const auto& entry) static {
        const auto& [index, buffer] = entry;
        return Buffer_binding{.index = static_cast<NSUInteger>(index), .buffer = buffer};
    }) | std::ranges::to<std::vector>();
}

struct Tiled_scene {
    id<MTLBuffer> view;
    id<MTLBuffer> shapes;
    id<MTLBuffer> placements;
    id<MTLBuffer> tiles;
    id<MTLBuffer> segments;
    id<MTLBuffer> bins;
    id<MTLBuffer> references;
    id<MTLBuffer> paints;
    id<MTLBuffer> stops;
    id<MTLBuffer> mesh;
    id<MTLBuffer> hulls;
    id<MTLBuffer> areas;
    std::uint32_t deepest{};
    std::vector<Step> steps{};

    auto resolve_buffers() const -> std::vector<Buffer_binding> { return numbered(std::array{view, shapes, placements, tiles, segments, bins, references, paints, stops, mesh, hulls, areas}); }
};

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr auto polygon = [](std::span<const simd_float2> corners) static {
    return std::views::indices(corners.size())
           | std::views::transform([corners](std::size_t at) { return vector_line(corners[at], corners[(at + 1U) % corners.size()]); })
           | std::ranges::to<std::vector>();
};

constexpr auto rectangle = [](float x, float y, float width, float height) static {
    const std::array<simd_float2, 4> corners{{{x, y}, {x + width, y}, {x + width, y + height}, {x, y + height}}};
    return polygon(corners);
};

constexpr auto polyline = [](std::span<const simd_float2> points) static { return points | std::views::adjacent_transform<2>(vector_line) | std::ranges::to<std::vector>(); };

constexpr auto coverage = [](float pixel, float start, float end) static { return std::max(0.0F, std::min(pixel + 1, end) - std::max(pixel, start)); };

template <typename Values>
auto uploaded(const Compute_harness& harness, const Values& values) -> id<MTLBuffer> {
    return values.empty() ? checked(harness.upload(std::views::single(std::ranges::range_value_t<Values>{}))) : checked(harness.upload(values));
}

auto tiled(const Compute_harness& harness, const Drawing& drawing) -> Tiled_scene {
    auto view = drawing.view();
    std::vector<vector_placement> placements(drawing.shapes.size());
    const auto placed = [&](vector_storage before, std::uint32_t index) { return vector_arranged(view, drawing.shapes.data(), drawing.strokes.data(), placements.data(), before, index); };
    const auto storage = std::ranges::fold_left(std::views::indices(view.shape_count), vector_storage{}, placed);
    REQUIRE(vector_drawable(view, storage));
    const auto curve_count = static_cast<std::uint32_t>(drawing.curves.size());
    const auto contour_count = static_cast<std::uint32_t>(drawing.contours.size());
    std::vector<vector_span> measured(curve_count);
    std::vector<vector_span> measured_in_view(storage.spans);
    vector_paths_measure(drawing.curves.data(), curve_count, drawing.contours.data(), contour_count, 0U, matrix_identity_float3x3, measured.data());
    const auto listed = std::max(1U,
        vector_placed_measure(view,
            drawing.shapes.data(),
            drawing.strokes.data(),
            drawing.dashes.data(),
            placements.data(),
            drawing.curves.data(),
            curve_count,
            drawing.contours.data(),
            contour_count,
            measured.data(),
            measured_in_view.data()));
    const auto grid = vector_tile_grid(view);
    const auto curves = uploaded(harness, drawing.curves);
    const auto contours = uploaded(harness, drawing.contours);
    const auto spans = uploaded(harness, measured);
    const auto placed_spans = uploaded(harness, measured_in_view);
    const auto pieces = uploaded(harness, std::vector<vector_piece>(listed));
    const auto unused = uploaded(harness, std::vector<std::uint32_t>{});
    const auto strokes = uploaded(harness, drawing.strokes);
    const auto dashes = uploaded(harness, drawing.dashes);
    const auto widths = uploaded(harness, drawing.widths);
    constexpr std::uint32_t arcs_a_piece = 256U;
    const auto capacity = arcs_a_piece * listed;
    const auto arcs = uploaded(harness, std::vector<vector_arc>(capacity));
    const auto totals = uploaded(harness, std::vector<vector_totals>(1U));
    const auto dense = uploaded(harness, std::vector<vector_tile_reference>(storage.tiles + 1UZ));
    std::vector<std::uint32_t> changes((grid.x + 1UZ) * (grid.y + 1UZ));
    Tiled_scene scene{
        .view = checked(harness.upload(std::views::single(view))),
        .shapes = uploaded(harness, drawing.shapes),
        .placements = uploaded(harness, placements),
        .tiles = uploaded(harness, std::vector<vector_tile>(storage.tiles + 1UZ)),
        .segments = uploaded(harness, std::vector<vector_segment>{}),
        .bins = uploaded(harness, std::vector<vector_tile_bin>(std::size_t{grid.x} * grid.y)),
        .references = uploaded(harness, std::vector<vector_tile_reference>(storage.references)),
        .paints = uploaded(harness, drawing.paints),
        .stops = uploaded(harness, std::vector<vector_ramp_stop>(drawing.stops.size())),
        .mesh = uploaded(harness, std::vector<vector_mesh_point>(drawing.mesh.size())),
        .hulls = uploaded(harness, std::vector<packed_float4>(vector_hulls_a_point * drawing.mesh.size())),
        .areas = uploaded(harness, std::vector<float>{}),
        .deepest = vector_deepest_tile(view, drawing.shapes.data(), placements.data(), changes.data())
    };
    const auto placing = [&] {
        return Step{Dispatch{
            .entry = "vector_segments",
            .grid = MTLSizeMake(capacity, 1, 1),
            .buffers = {
                {.index = 0U, .buffer = scene.view},
                {.index = 2U, .buffer = scene.placements},
                {.index = 3U, .buffer = scene.tiles},
                {.index = 4U, .buffer = scene.segments},
                {.index = 5U, .buffer = arcs},
                {.index = 6U, .buffer = totals}
            }
        }};
    };
    const std::vector<Step> counting{
        Step{test::metal::Fill{.buffer = scene.tiles, .value = 0U}},
        Step{test::metal::Fill{.buffer = totals, .value = 0U}},
        Step{Dispatch{
            .entry = "vector_pieces",
            .grid = MTLSizeMake(storage.curves, 1, 1),
            .buffers = numbered(std::array{
                scene.view, scene.shapes, scene.placements, totals, pieces, curves, contours, spans, strokes, dashes, unused, placed_spans, checked(harness.upload(std::views::single(listed)))
            })
        }},
        Step{Dispatch{
            .entry = "vector_arcs",
            .grid = MTLSizeMake(listed, 1, 1),
            .buffers = numbered(std::array{
                scene.view, scene.shapes, scene.placements, totals, arcs, curves, contours, spans, strokes, pieces, widths, placed_spans, checked(harness.upload(std::views::single(capacity)))
            })
        }},
        placing(),
        Step{Dispatch{
            .entry = "vector_tiles",
            .buffers =
                {{.index = 2U, .buffer = scene.placements},
                    {.index = 3U, .buffer = scene.tiles},
                    {.index = 4U, .buffer = totals},
                    {.index = 5U, .buffer = dense},
                    {.index = 6U, .buffer = checked(harness.upload(std::views::single(storage.tiles + 1U)))}},
            .threadgroups = MTLSizeMake(drawing.shapes.size(), 1, 1)
        }}
    };
    const auto found = checked(harness.run(counting).and_then([&](const auto&) { return harness.read<vector_totals>(totals); })).front();
    REQUIRE(found.pieces <= listed);
    REQUIRE(found.arcs <= capacity);
    view.segment_capacity = found.segments + 1U;
    scene.view = checked(harness.upload(std::views::single(view)));
    scene.segments = uploaded(harness, std::vector<vector_segment>(view.segment_capacity));
    const std::size_t texels = std::size_t{view.tile_size} * view.tile_size;
    scene.areas = uploaded(harness, std::vector<std::uint32_t>(texels * found.coverage));
    const auto checkpoints = checked(harness.buffer(std::max(texels * vector_sample_rows * vector_sample_columns * found.checkpoints, 1UZ) * sizeof(std::int32_t)));
    scene.steps = counting;
    scene.steps.emplace_back(Dispatch{
        .entry = "vector_paint_colors",
        .grid = MTLSizeMake(drawing.paints.size(), 1, 1),
        .buffers = {
            {.index = 0U, .buffer = scene.view},
            {.index = 7U, .buffer = scene.paints},
            {.index = 8U, .buffer = uploaded(harness, drawing.stops)},
            {.index = 9U, .buffer = uploaded(harness, drawing.mesh)},
            {.index = 10U, .buffer = scene.hulls},
            {.index = 11U, .buffer = scene.stops},
            {.index = 12U, .buffer = scene.mesh}
        }
    });
    scene.steps.push_back(placing());
    std::ranges::for_each(std::views::indices(vector_dense_rounds(found)), [&](std::uint32_t round) {
        const auto request = vector_dense_at(found, storage.tiles + 1U, round);
        const auto work = vector_dense_grid(view, found, request);
        scene.steps.emplace_back(Dispatch{
            .entry = "vector_dense_areas",
            .grid = MTLSizeMake(work.x, work.y, work.z),
            .buffers =
                numbered(std::array{scene.view, scene.shapes, scene.placements, scene.tiles, scene.segments, dense, scene.areas, checkpoints, checked(harness.upload(std::views::single(request)))})
        });
    });
    const auto rows = uploaded(harness, std::vector<vector_tile_row>(grid.y));
    const auto row_shapes = uploaded(harness, std::vector<std::uint32_t>(storage.row_shapes));
    scene.steps.emplace_back(Dispatch{
        .entry = "vector_tile_rows",
        .buffers =
            {{.index = 0U, .buffer = scene.view}, {.index = 1U, .buffer = scene.shapes}, {.index = 2U, .buffer = scene.placements}, {.index = 8U, .buffer = rows}, {.index = 9U, .buffer = row_shapes}},
        .threadgroups = MTLSizeMake(grid.y, 1, 1)
    });
    scene.steps.emplace_back(Dispatch{
        .entry = "vector_tile_bins",
        .grid = MTLSizeMake(grid.x, grid.y, 1),
        .buffers =
            {{.index = 0U, .buffer = scene.view},
                {.index = 1U, .buffer = scene.shapes},
                {.index = 2U, .buffer = scene.placements},
                {.index = 3U, .buffer = scene.tiles},
                {.index = 5U, .buffer = scene.bins},
                {.index = 6U, .buffer = scene.references},
                {.index = 7U, .buffer = scene.paints},
                {.index = 8U, .buffer = rows},
                {.index = 9U, .buffer = row_shapes}},
        .simd_rows = true
    });
    return scene;
}

auto rendered(const Drawing& drawing, Pipeline pipeline = Pipeline::compute) -> std::vector<std::array<float, 4>> {
    @autoreleasepool {
        const auto harness = checked(Compute_harness::open());
        auto scene = tiled(harness, drawing);
        const auto extent = MTLSizeMake(drawing.viewport.x, drawing.viewport.y, 1);
        const auto compute = [&] {
            auto buffers = scene.resolve_buffers();
            buffers.push_back({.index = 12U, .buffer = uploaded(harness, std::vector<simd_float4>(std::size_t{drawing.viewport.x} * drawing.viewport.y))});
            const auto resolved = [&](std::uint32_t pass) {
                auto own = buffers;
                own.push_back({.index = 13U, .buffer = checked(harness.upload(std::views::single(vector_resolve_request{.first = pass, .last = pass + 1U >= scene.deepest ? 1U : 0U})))});
                return Dispatch{.entry = "vector_resolve_nested", .grid = extent, .buffers = std::move(own)};
            };
            const auto last = std::max(scene.deepest, 1U) - 1U;
            const auto target = checked(harness.texture(extent, MTLPixelFormatRGBA32Float, MTLTextureUsageShaderWrite));
            std::ranges::for_each(std::views::indices(last), [&](std::uint32_t pass) {
                auto step = resolved(pass);
                step.textures = {{.index = 0, .texture = target}};
                scene.steps.emplace_back(std::move(step));
            });
            return rgba32f_pass(harness, resolved(last), std::move(scene.steps));
        };
        const auto render = [&] {
            const auto target = checked(harness.texture(extent, MTLPixelFormatRGBA32Float, MTLTextureUsageRenderTarget));
            const simd_float4 clear = drawing.background;
            const auto buffers = scene.resolve_buffers();
            scene.steps.emplace_back(Render_pass{
                .label = "vector_render",
                .colors =
                    {{.texture = target,
                        .clear =
                            MTLClearColorMake(static_cast<double>(clear.x * clear.w), static_cast<double>(clear.y * clear.w), static_cast<double>(clear.z * clear.w), static_cast<double>(clear.w))}},
                .draws = {
                    {.vertex_entry = "vector_quad_vertex",
                        .fragment_entry = "vector_resolve_fragment",
                        .vertex_buffers = {buffers[0], buffers[1], buffers[2]},
                        .fragment_buffers = {buffers[0], buffers[1], buffers[2], buffers[3], buffers[4], buffers[7], buffers[8], buffers[9], buffers[10], buffers[11]},
                        .primitive = MTLPrimitiveTypeTriangleStrip,
                        .vertex_count = 4U,
                        .instance_count = drawing.shapes.size()}
                }
            });
            return checked(harness.run(scene.steps).and_then([&](const auto&) { return harness.read_texture<std::array<float, 4>>(target); }));
        };
        return pipeline == Pipeline::compute ? compute() : render();
    }
}

template <int Side = 32, typename Inside>
auto supersampled(simd_uint2 viewport, Inside inside) -> std::vector<double> {
    return std::views::indices(viewport.x * viewport.y) | std::views::transform([=](std::uint32_t pixel) {
        const auto inked = std::ranges::count_if(std::views::indices(Side * Side), [&](int sample) {
            const double x = pixel % viewport.x + (sample % Side + 0.5) / Side;
            const auto row = pixel / viewport.x;
            const int lane = sample / Side;
            const double y = row + (lane + 0.5) / Side;
            return inside(simd_double2{x, y});
        });
        return static_cast<double>(inked) / (Side * Side);
    }) | std::ranges::to<std::vector>();
}

auto check_alpha(const std::vector<std::array<float, 4>>& pixels, const std::vector<double>& expected, double tolerance) -> void {
    const auto alpha = pixels | std::views::transform([](const auto& pixel) static { return static_cast<double>(pixel[3]); });
    CHECK_THAT(alpha, Catch::Matchers::RangeEquals(expected, test::Tolerance{.absolute = tolerance}));
}

constexpr auto from_segment = [](simd_double2 at, simd_double2 start, simd_double2 end) static {
    const simd_double2 along = end - start;
    return simd_distance(at, start + std::clamp(simd_dot(at - start, along) / simd_length_squared(along), 0.0, 1.0) * along);
};

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Fill and stroke share the exact area their edges cut from a pixel", "[gpu][vector]") {
    const auto pipeline = GENERATE(Pipeline::compute, Pipeline::render);
    const float width = GENERATE(0.25F, 1.0F, 3.0F);
    const float edge = GENERATE(2.0F, 2.25F, 2.5F);
    CAPTURE(pipeline, width, edge);
    Drawing drawing{.viewport = {13, 16}};
    const auto box = drawing.outline(rectangle(edge, 4, 8, 8));
    drawing.draw(box, drawing.solid(1, 0, 0, 0.5F)).over = 1U;
    auto& line = drawing.draw(box, drawing.solid(0, 1, 0, 0.5F));
    line.stroke = drawing.stroke([&](vector_stroke& pen) {
        pen.width = width;
        pen.miter_limit = 4;
    });
    line.drawn = 0U;
    const auto pixels = rendered(drawing, pipeline);
    std::ranges::for_each(std::views::indices(6UZ), [&](std::size_t column) {
        const auto left = static_cast<float>(column);
        const float green = 0.5F * coverage(left, edge - width / 2, edge + width / 2);
        const float red = 0.5F * std::clamp(left + 1 - edge, 0.0F, 1.0F) - 0.25F * coverage(left, edge, edge + width / 2);
        const float blue = (1 - red - green) / 4;
        CAPTURE(column);
        CHECK_THAT(pixels[8UZ * drawing.viewport.x + column], Catch::Matchers::RangeEquals(std::array{red, green, blue, red + green + blue}, test::Tolerance{.absolute = 2 * lattice_tolerance}));
    });
}

TEST_CASE("Overlapping contours follow the fill rule and agree with dense samples", "[gpu][vector]") {
    const auto rule = GENERATE(vector_fill_rule_non_zero, vector_fill_rule_even_odd);
    const auto tile_size = GENERATE(8U, 16U);
    CAPTURE(rule, tile_size);
    const auto star = std::views::indices(5) | std::views::transform([](int at) static {
        const double turn = at * 4 * std::numbers::pi / 5 + 0.3;
        return simd_float2{static_cast<float>(24.3 + 21 * std::cos(turn)), static_cast<float>(23.6 + 21 * std::sin(turn))};
    }) | std::ranges::to<std::vector>();
    Drawing drawing{.viewport = {48, 48}, .tile_size = tile_size, .background = {}};
    drawing.draw(drawing.outline(polygon(star)), drawing.solid(1, 1, 1, 1), blending_mode_code_normal, rule);
    const auto winding = [&](simd_double2 at) {
        const auto crossed = std::views::indices(star.size()) | std::views::transform([&](std::size_t index) {
            const simd_double2 start = simd_double(star[index]);
            const simd_double2 end = simd_double(star[(index + 1U) % star.size()]);
            const bool spans = (start.y <= at.y) != (end.y <= at.y);
            return spans && start.x + (at.y - start.y) / (end.y - start.y) * (end.x - start.x) < at.x ? (start.y < end.y ? 1 : -1) : 0;
        });
        const int total = std::ranges::fold_left(crossed, 0, std::plus{});
        return rule == vector_fill_rule_even_odd ? total % 2 != 0 : total != 0;
    };
    check_alpha(rendered(drawing), supersampled(drawing.viewport, winding), sampled_tolerance);
}

TEST_CASE("A single curve that ends where it starts encloses its loop", "[gpu][vector]") {
    constexpr std::array<simd_double2, 4> controls{{{6.3, 4.2}, {58.1, 12.7}, {9.4, 61.6}, {6.3, 4.2}}};
    constexpr int steps = 2'000;
    const auto line = std::views::indices(steps + 1) | std::views::transform([&](int step) {
        const double t = static_cast<double>(step) / steps;
        const double left = 1 - t;
        return left * left * left * controls[0] + 3 * left * left * t * controls[1] + 3 * left * t * t * controls[2] + t * t * t * controls[3];
    }) | std::ranges::to<std::vector>();
    Drawing drawing{.viewport = {40, 40}, .background = {}};
    const auto loop = std::views::single(vector_cubic(simd_float(controls[0]), simd_float(controls[1]), simd_float(controls[2]), simd_float(controls[3])));
    drawing.draw(drawing.outline(loop), drawing.solid(1, 1, 1, 1));
    const auto inside = [&](simd_double2 at) {
        return std::ranges::count_if(line | std::views::adjacent<2>, [at](const auto& ends) {
            const auto& [start, end] = ends;
            return (start.y <= at.y) != (end.y <= at.y) && start.x + (at.y - start.y) / (end.y - start.y) * (end.x - start.x) < at.x;
        }) % 2 != 0;
    };
    const auto expected = supersampled<8>(drawing.viewport, inside);
    REQUIRE(std::ranges::max(expected) == 1.0);
    check_alpha(rendered(drawing), expected, 0.08);
}

TEST_CASE("A circle of four conics keeps its radius at a size four cubics miss by two pixels", "[gpu][vector]") {
    constexpr float radius = 8'000;
    const float turn = GENERATE(0.33F, 0.785F);
    CAPTURE(turn);
    const float weight = std::numbers::sqrt2_v<float> / 2;
    const simd_float2 center = simd_float2{16, 16} - radius * simd_float2{std::cos(turn), std::sin(turn)};
    const auto at = [=](float x, float y) -> packed_float2 { return center + radius * simd_float2{x, y}; };
    const std::array verbs{vector_verb_move, vector_verb_conic, vector_verb_conic, vector_verb_conic, vector_verb_conic, vector_verb_close};
    const std::array points{at(1, 0), at(1, 1), at(0, 1), at(-1, 1), at(-1, 0), at(-1, -1), at(0, -1), at(1, -1), at(1, 0)};
    const std::array weights{weight, weight, weight, weight};
    const vector_path path{.verb_count = verbs.size(), .sample_count = 0U, .seed = 0U, .revision = 0U};
    const vector_paths paths{
        .paths = &path,
        .path_count = 1,
        .verbs = verbs.data(),
        .verb_count = verbs.size(),
        .points = points.data(),
        .point_count = points.size(),
        .weights = weights.data(),
        .weight_count = weights.size(),
        .samples = nullptr,
        .sample_count = 0U
    };
    std::array<vector_curve, 4> curves{};
    std::array<vector_contour, 1> contours{};
    const auto made = vector_paths_outline(paths, curves.data(), contours.data(), nullptr);
    REQUIRE(made.curve_count == curves.size());
    REQUIRE(made.contour_count == contours.size());
    CHECK(contours.front().closed == 1U);
    Drawing drawing{.viewport = {32, 32}, .background = {}};
    drawing.draw(drawing.outline(curves), drawing.solid(1, 1, 1, 1));
    const auto inside = [=](simd_double2 point) { return simd_distance(point, simd_double(center)) <= static_cast<double>(radius); };
    check_alpha(rendered(drawing), supersampled(drawing.viewport, inside), sampled_tolerance);
}

TEST_CASE("Strokes drawn over themselves cover each point once, level runs included", "[gpu][vector]") {
    const std::array<simd_float2, 4> bend{{{2, 7.1F}, {11.4F, 8.47F}, {20, 8.47F}, {29, 12}}};
    const auto passes = GENERATE(1U, 2U, 3U);
    CAPTURE(passes);
    Drawing drawing{.viewport = {32, 16}, .background = {}};
    const auto pieces = polyline(bend);
    const auto there = std::views::repeat(pieces, passes) | std::views::join | std::ranges::to<std::vector>();
    const auto first = drawing.outline(there, false);
    drawing.contours = std::views::indices(passes)
                       | std::views::transform([](std::uint32_t pass) static { return vector_contour{.first_curve = 3U * pass, .curve_count = 3U, .closed = 0U}; })
                       | std::ranges::to<std::vector>();
    drawing.draw(first, drawing.solid(1, 1, 1, 1)).stroke = drawing.stroke([](vector_stroke& pen) static {
        pen.width = 2.2F;
        pen.start_cap = pen.end_cap = vector_cap_round;
        pen.join = vector_join_round;
    });
    const auto inside = [&](simd_double2 at) {
        return std::ranges::any_of(bend | std::views::adjacent<2>, [at](const auto& ends) { return from_segment(at, simd_double(std::get<0>(ends)), simd_double(std::get<1>(ends))) <= 1.1; });
    };
    check_alpha(rendered(drawing), supersampled(drawing.viewport, inside), sampled_tolerance);
}

TEST_CASE("Dashes keep their arc length around a circle", "[gpu][vector]") {
    constexpr float radius = 20;
    constexpr float handle = 0.551915F * radius;
    constexpr simd_float2 center{24.3F, 23.8F};
    const auto at = [=](float x, float y) { return center + simd_float2{x, y}; };
    const std::array quarters{
        vector_cubic(at(radius, 0), at(radius, handle), at(handle, radius), at(0, radius)),
        vector_cubic(at(0, radius), at(-handle, radius), at(-radius, handle), at(-radius, 0)),
        vector_cubic(at(-radius, 0), at(-radius, -handle), at(-handle, -radius), at(0, -radius)),
        vector_cubic(at(0, -radius), at(handle, -radius), at(radius, -handle), at(radius, 0))
    };
    constexpr double period = 2 * std::numbers::pi * static_cast<double>(radius) / 12;
    Drawing drawing{.viewport = {48, 48}, .background = {}, .dashes = {static_cast<float>(period * 0.6), static_cast<float>(period * 0.4)}};
    drawing.draw(drawing.outline(quarters), drawing.solid(1, 1, 1, 1)).stroke = drawing.stroke([](vector_stroke& pen) static {
        pen.width = 5;
        pen.dash_count = 2;
    });
    const auto inside = [=](simd_double2 point) {
        const simd_double2 from = point - simd_double(center);
        const double turn = std::atan2(from.y, from.x) / (2 * std::numbers::pi);
        const double phase = 12 * (turn < 0 ? turn + 1 : turn);
        return std::abs(simd_length(from) - static_cast<double>(radius)) <= 2.5 && phase - std::floor(phase) < 0.6;
    };
    check_alpha(rendered(drawing), supersampled(drawing.viewport, inside), 0.05);
}

TEST_CASE("Dashes follow arc length on a long curve, drawing nothing where only its hull is in view", "[gpu][vector]") {
    const float shift = GENERATE(0.0F, 24.0F);
    CAPTURE(shift);
    constexpr double on = 5;
    constexpr double off = 3;
    constexpr int steps = 4'000;
    const auto along = [shift](double t) { return simd_double2{70 * t * t * t, 70 * (1 - t) * (1 - t) * (1 - t)} - 30 + static_cast<double>(shift); };
    const auto line = std::views::indices(steps + 1) | std::views::transform([&](int step) { return along(static_cast<double>(step) / steps); }) | std::ranges::to<std::vector>();
    const auto pieces = line | std::views::pairwise_transform([](simd_double2 one, simd_double2 other) static { return simd_distance(one, other); }) | std::ranges::to<std::vector>();
    std::vector<double> traveled(line.size());
    std::partial_sum(pieces.begin(), pieces.end(), std::next(traveled.begin()));
    Drawing drawing{.viewport = {16, 16}, .background = {}, .dashes = {static_cast<float>(on), static_cast<float>(off)}};
    const simd_float2 start{shift - 30, shift + 40};
    const simd_float2 corner{shift - 30, shift - 30};
    const auto path = drawing.outline(std::views::single(vector_cubic(start, corner, corner, simd_float2{shift + 40, shift - 30})), false);
    drawing.draw(path, drawing.solid(1, 1, 1, 1)).stroke = drawing.stroke([](vector_stroke& pen) static {
        pen.width = 3;
        pen.dash_count = 2;
    });
    const auto inside = [&](simd_double2 at) {
        const auto nearest = std::ranges::min_element(line, {}, [at](simd_double2 point) { return simd_distance_squared(at, point); });
        return simd_distance(at, *nearest) <= 1.5 && std::fmod(traveled[static_cast<std::size_t>(nearest - line.begin())], on + off) < on;
    };
    const auto expected = supersampled<8>(drawing.viewport, inside);
    REQUIRE((std::ranges::max(expected) > 0) == (shift > 0));
    check_alpha(rendered(drawing), expected, 0.08);
}

TEST_CASE("Dashes measure a straight curve by its length wherever its controls sit on the line", "[gpu][vector]") {
    const auto controls = GENERATE(simd_float2{4, 6}, simd_float2{22, 42}, simd_float2{50, 60});
    CAPTURE(controls.x, controls.y);
    Drawing drawing{.viewport = {64, 16}, .background = {}, .dashes = {5, 3}};
    drawing.draw(drawing.outline(std::views::single(vector_cubic(simd_float2{2, 8}, simd_float2{controls.x, 8}, simd_float2{controls.y, 8}, simd_float2{62, 8})), false), drawing.solid(1, 1, 1, 1))
        .stroke = drawing.stroke([](vector_stroke& pen) static {
        pen.width = 3;
        pen.dash_count = 2;
    });
    const auto inside = [](simd_double2 at) static { return std::abs(at.y - 8) <= 1.5 && at.x >= 2 && at.x <= 62 && std::fmod(at.x - 2, 8.0) < 5; };
    check_alpha(rendered(drawing), supersampled(drawing.viewport, inside), sampled_tolerance);
}

TEST_CASE("Dashes in pixels keep their length along a line and a curve that recede", "[gpu][vector]") {
    const auto controls = GENERATE(std::array<simd_double2, 4>{{{-20, 2}, {-8, 14}, {4, 26}, {16, 38}}}, std::array<simd_double2, 4>{{{-24, 2}, {30, 6}, {-20, 40}, {24, 44}}});
    constexpr double on = 5;
    constexpr double off = 3;
    constexpr int steps = 1'000;
    const auto shown = [](simd_double2 at) static {
        const double depth = 1 + 0.03 * at.y;
        return simd_double2{(at.x + 32 * depth) / depth, (4 * depth + 1.6 * at.y) / depth};
    };
    const auto line = std::views::indices(steps + 1) | std::views::transform([&](int step) {
        const double t = static_cast<double>(step) / steps;
        const double left = 1 - t;
        return shown(left * left * left * controls[0] + 3 * left * left * t * controls[1] + 3 * left * t * t * controls[2] + t * t * t * controls[3]);
    }) | std::ranges::to<std::vector>();
    const auto pieces = line | std::views::pairwise_transform([](simd_double2 one, simd_double2 other) static { return simd_distance(one, other); }) | std::ranges::to<std::vector>();
    std::vector<double> traveled(line.size());
    std::partial_sum(pieces.begin(), pieces.end(), std::next(traveled.begin()));
    Drawing drawing{
        .viewport = {64, 48},
        .scene = {.c0 = {.x = 1, .y = 0, .z = 0}, .c1 = {.x = 32 * 0.03F, .y = 4 * 0.03F + 1.6F, .z = 0.03F}, .c2 = {.x = 32, .y = 4, .z = 1}},
        .background = {},
        .dashes = {static_cast<float>(on), static_cast<float>(off)}
    };
    const auto path = std::views::single(vector_cubic(simd_float(controls[0]), simd_float(controls[1]), simd_float(controls[2]), simd_float(controls[3])));
    drawing.draw(drawing.outline(path, false), drawing.solid(1, 1, 1, 1)).stroke = drawing.stroke([](vector_stroke& pen) static {
        pen.width = 3;
        pen.dash_count = 2;
        pen.space = vector_width_space_pixels;
    });
    const auto inside = [&](simd_double2 at) {
        const auto nearest = std::ranges::min_element(line, {}, [at](simd_double2 point) { return simd_distance_squared(at, point); });
        const bool beyond = nearest == line.begin() || std::next(nearest) == line.end();
        return !beyond && simd_distance(at, *nearest) <= 1.5 && std::fmod(traveled[static_cast<std::size_t>(nearest - line.begin())], on + off) < on;
    };
    check_alpha(rendered(drawing), supersampled<8>(drawing.viewport, inside), 0.08);
}

TEST_CASE("Dash patterns longer than a line are drawn whole, and one that ends at a path's start leaves no mark", "[gpu][vector]") {
    Drawing drawing{.viewport = {80, 24}, .background = {}};
    const auto lengths = std::views::indices(70) | std::views::transform([](int at) static { return at % 2 == 0 ? 1.0F + static_cast<float>(at % 3) : 1.0F; }) | std::ranges::to<std::vector>();
    drawing.dashes = lengths;
    drawing.dashes.append_range(std::array{5.0F, 3.0F});
    const auto dashed = [&](float height, std::uint32_t first, std::uint32_t count, float phase) {
        drawing.draw(drawing.outline(std::views::single(vector_line(simd_float2{4, height}, simd_float2{76, height})), false), drawing.solid(1, 1, 1, 1)).stroke =
            drawing.stroke([&](vector_stroke& pen) {
                pen.width = 3;
                pen.first_dash = first;
                pen.dash_count = count;
                pen.dash_phase = phase;
            });
    };
    dashed(6, 0, 70, 0);
    dashed(18, 70, 2, 5);
    std::vector<double> ends(lengths.size());
    std::partial_sum(lengths.begin(), lengths.end(), ends.begin());
    const auto inside = [&](simd_double2 at) {
        const double along = at.x - 4;
        const bool within = along >= 0 && along <= 72;
        const auto entry = std::ranges::upper_bound(ends, along) - ends.begin();
        return within && ((std::abs(at.y - 6) <= 1.5 && entry % 2 == 0) || (std::abs(at.y - 18) <= 1.5 && std::fmod(along + 5, 8.0) < 5));
    };
    check_alpha(rendered(drawing), supersampled(drawing.viewport, inside), sampled_tolerance);
}

TEST_CASE("Dashes of no length leave a round dot at every period, corners included", "[gpu][vector]") {
    Drawing drawing{.viewport = {24, 24}, .background = {}, .dashes = {0, 6}};
    drawing.draw(drawing.outline(rectangle(6, 6, 12, 12)), drawing.solid(1, 1, 1, 1)).stroke = drawing.stroke([](vector_stroke& pen) static {
        pen.width = 3;
        pen.dash_count = 2;
        pen.start_cap = pen.end_cap = vector_cap_round;
    });
    const auto inside = [](simd_double2 at) static {
        return std::ranges::any_of(std::views::indices(9), [at](int dot) {
            const int row = dot / 3;
            return dot != 4 && simd_distance(at, simd_double2{6.0 + 6 * (dot % 3), 6.0 + 6 * row}) <= 1.5;
        });
    };
    check_alpha(rendered(drawing), supersampled(drawing.viewport, inside), sampled_tolerance);
}

TEST_CASE("Strokes set to one side of a sharp outline fill the band between it and its parallel", "[gpu][vector]") {
    const float side = GENERATE(1.0F, -1.0F);
    CAPTURE(side);
    constexpr std::array<simd_float2, 3> corners{{{4.3F, 5.2F}, {59.6F, 9.1F}, {8.7F, 30.4F}}};
    Drawing drawing{.viewport = {72, 40}, .background = {}};
    drawing.draw(drawing.outline(polygon(corners)), drawing.solid(1, 1, 1, 1)).stroke = drawing.stroke([&](vector_stroke& pen) {
        pen.width = 5;
        pen.offset = 2.5F * side;
        pen.miter_limit = 10;
    });
    const auto inside = [&](simd_double2 at) {
        const double depth = std::ranges::min(std::views::indices(corners.size()) | std::views::transform([&](std::size_t index) {
            const simd_double2 corner = simd_double(corners[index]);
            const simd_double2 along = simd_normalize(simd_double(corners[(index + 1U) % corners.size()]) - corner);
            return simd_dot(at - corner, simd_double2{-along.y, along.x});
        }));
        return depth * static_cast<double>(side) >= 0 && depth * static_cast<double>(side) <= 5;
    };
    check_alpha(rendered(drawing), supersampled(drawing.viewport, inside), sampled_tolerance);
}

TEST_CASE("Masks multiply their opacity over the area all shapes share", "[gpu][vector]") {
    const auto pipeline = GENERATE(Pipeline::compute, Pipeline::render);
    const float opacity = GENERATE(0.0F, 0.375F, 1.0F);
    CAPTURE(pipeline, opacity);
    Drawing drawing{.viewport = {12, 8}};
    const auto body = drawing.outline(rectangle(0, 0, 12, 8));
    const auto across = drawing.outline(rectangle(2.25F, 0, 6, 8));
    const auto down = drawing.outline(rectangle(0, 1.25F, 12, 4));
    drawing.draw(down, drawing.solid(1, 1, 1, 0.5F)).drawn = 0U;
    auto& nested = drawing.draw(across, drawing.solid(1, 1, 1, opacity));
    nested.drawn = 0U;
    nested.mask = 0U;
    drawing.draw(body, drawing.solid(1, 0, 0, 0.5F)).mask = 1U;
    const auto pixels = rendered(drawing, pipeline);
    const auto expected = std::views::indices(96) | std::views::transform([=](int index) {
        const int row = index / 12;
        const float shared = coverage(static_cast<float>(index % 12), 2.25F, 8.25F) * coverage(static_cast<float>(row), 1.25F, 5.25F);
        const float red = 0.25F * opacity * shared;
        return std::array{red, 0.0F, (1 - red) / 4, red + (1 - red) / 4};
    }) | std::ranges::to<std::vector>();
    CHECK_THAT(pixels | std::views::join, Catch::Matchers::RangeEquals(expected | std::views::join, test::Tolerance{.absolute = lattice_tolerance}));
}

TEST_CASE("Shapes show nothing in tiles their mask surrounds without reaching", "[gpu][vector]") {
    const auto pipeline = GENERATE(Pipeline::compute, Pipeline::render);
    CAPTURE(pipeline);
    constexpr std::array<simd_float2, 3> corners{{{0, 0}, {40, 40}, {0, 40}}};
    Drawing drawing{.viewport = {40, 40}, .background = {}};
    drawing.draw(drawing.outline(polygon(corners)), drawing.solid(1, 1, 1, 1)).drawn = 0U;
    drawing.draw(drawing.outline(rectangle(0, 0, 40, 40)), drawing.solid(1, 1, 1, 1)).mask = 0U;
    const auto expected = std::views::indices(1600) | std::views::transform([](int pixel) static {
        return pixel % 40 < pixel / 40 ? 1.0 : pixel % 40 == pixel / 40 ? 0.5 : 0.0;
    }) | std::ranges::to<std::vector>();
    check_alpha(rendered(drawing, pipeline), expected, lattice_tolerance);
}

TEST_CASE("Strokes stay above an opaque layer in tiles their fill leaves empty", "[gpu][vector]") {
    const auto pipeline = GENERATE(Pipeline::compute, Pipeline::render);
    CAPTURE(pipeline);
    Drawing drawing{.viewport = {40, 24}, .background = {}};
    drawing.draw(drawing.outline(rectangle(0, 0, 40, 24)), drawing.solid(0, 0, 1, 1));
    const auto box = drawing.outline(rectangle(16, 8, 8, 8));
    drawing.draw(box, drawing.solid(1, 0, 0, 1)).over = 2U;
    auto& line = drawing.draw(box, drawing.solid(0, 1, 0, 1));
    line.drawn = 0U;
    line.stroke = drawing.stroke([](vector_stroke& pen) static {
        pen.width = 4;
        pen.miter_limit = 4;
    });
    const auto within = [](int pixel, int margin) static { return pixel % 40 >= 16 - margin && pixel % 40 < 24 + margin && pixel / 40 >= 8 - margin && pixel / 40 < 16 + margin; };
    const auto expected = std::views::indices(960) | std::views::transform([&](int pixel) {
        return within(pixel, -2) ? std::array<float, 4>{1, 0, 0, 1} : within(pixel, 2) ? std::array<float, 4>{0, 1, 0, 1} : std::array<float, 4>{0, 0, 1, 1};
    }) | std::ranges::to<std::vector>();
    const auto pixels = rendered(drawing, pipeline);
    CHECK_THAT(pixels | std::views::join, Catch::Matchers::RangeEquals(expected | std::views::join, test::Tolerance{.absolute = 1e-5}));
}

TEST_CASE("Painter order holds across threadgroups and opaque tiles", "[gpu][vector]") {
    const auto pipeline = GENERATE(Pipeline::compute, Pipeline::render);
    const auto layers = GENERATE(31U, 33U, 257U);
    CAPTURE(pipeline, layers);
    constexpr simd_uint2 viewport{45, 29};
    Drawing drawing{.viewport = viewport, .background = {0, 0, 0, 1}};
    const auto level = [](std::uint32_t layer) static { return static_cast<float>(layer * 37U % 101U) / 100.0F; };
    const auto box = [](std::uint32_t layer) static { return simd_float4{static_cast<float>(layer * 13U % 40U), static_cast<float>(layer * 7U % 24U), 16, 12}; };
    std::ranges::for_each(std::views::indices(layers), [&](std::uint32_t layer) {
        const float value = level(layer);
        const simd_float4 at = box(layer);
        drawing.draw(drawing.outline(rectangle(at.x, at.y, at.z, at.w)), drawing.solid(value, value, value, layer % 3U == 0U ? 1.0F : 0.5F));
    });
    const auto expected = std::views::indices(viewport.x * viewport.y) | std::views::transform([&](std::uint32_t pixel) {
        return std::ranges::fold_left(std::views::indices(layers), 0.0F, [&](float under, std::uint32_t layer) {
            const simd_float4 at = box(layer);
            const auto x = static_cast<float>(pixel % viewport.x);
            const auto row = pixel / viewport.x;
            const auto y = static_cast<float>(row);
            const bool inside = x >= at.x && x < at.x + at.z && y >= at.y && y < at.y + at.w;
            return inside ? std::lerp(under, level(layer), layer % 3U == 0U ? 1.0F : 0.5F) : under;
        });
    });
    const auto red = rendered(drawing, pipeline) | std::views::transform([](const auto& pixel) static { return pixel[0]; }) | std::ranges::to<std::vector>();
    CHECK_THAT(red, Catch::Matchers::RangeEquals(expected, test::Tolerance{.absolute = 1e-5}));
}

TEST_CASE("Dissolve selects opaque ink or untouched backdrop at the ink's coverage rate", "[gpu][vector]") {
    const auto pipeline = GENERATE(Pipeline::compute, Pipeline::render);
    CAPTURE(pipeline);
    Drawing drawing{.viewport = {64, 64}, .background = {0, 0, 1, 1}};
    drawing.draw(drawing.outline(rectangle(0, 0, 64, 64)), drawing.solid(1, 0, 0, 0.25F), blending_mode_code_dissolve);
    const auto pixels = rendered(drawing, pipeline);
    const auto marked = std::ranges::count(pixels, std::array<float, 4>{1, 0, 0, 1});
    CHECK(marked + std::ranges::count(pixels, std::array<float, 4>{0, 0, 1, 1}) == std::ssize(pixels));
    CHECK(marked >= 886);
    CHECK(marked <= 1162);
}

TEST_CASE("Radial gradients take the larger circle through each point, focus inside or outside", "[gpu][vector]") {
    const auto focus = GENERATE(simd_float2{0, 0}, simd_float2{0.6F, 0.3F}, simd_float2{1.8F, 0.3F});
    constexpr double focus_radius = 0.1;
    CAPTURE(focus.x);
    Drawing drawing{.viewport = {40, 40}, .background = {}, .stops = {{.color = {0, 0, 0, 1}, .position = 0}, {.color = {1, 1, 1, 1}, .position = 1}}};
    const auto ink = drawing.paint([&](vector_paint& paint) {
        paint.frame = {.rows = {{0.0625F, 0}, {0, 0.0625F}, {-1.25F, -1.25F}}};
        paint.focus = focus;
        paint.focus_radius = static_cast<float>(focus_radius);
        paint.count = 2;
        paint.kind = vector_paint_kind_radial;
    });
    drawing.draw(drawing.outline(rectangle(0, 0, 40, 40)), ink);
    const auto pixels = rendered(drawing);
    std::ranges::for_each(std::views::indices(1600UZ), [&](std::size_t index) {
        const auto row = index / 40UZ;
        const simd_double2 at = (simd_double2{static_cast<double>(index % 40UZ), static_cast<double>(row)} + 0.5) * 0.0625 - 1.25;
        const auto outside = [&](double t) { return simd_distance(at, simd_double(focus) * (1 - t)) - (focus_radius + t * (1 - focus_radius)); };
        const auto level = static_cast<double>(pixels[index][0]);
        const bool crosses_an_end = std::min(std::abs(outside(0)), std::abs(outside(1))) < 0.0625;
        CAPTURE(index, level);
        CHECK((pixels[index][3] < 0.999F || crosses_an_end || level <= 1e-5 || level >= 1 - 1e-5 || std::abs(outside(level)) < 0.01));
    });
}

TEST_CASE("Gradients average a hard stop and a conic seam over the pixels they cross", "[gpu][vector]") {
    const auto kind = GENERATE(vector_paint_kind_linear, vector_paint_kind_conic);
    CAPTURE(kind);
    const bool conic = kind == vector_paint_kind_conic;
    const vector_stop dark{.color = {0, 0, 0, 1}, .position = 0};
    const auto stop = [&](float level, float position) { return vector_stop{.color = {level, level, level, 1}, .position = position}; };
    Drawing drawing{.viewport = {64, 16}, .background = {}, .stops = conic ? std::vector{dark, stop(1, 1)} : std::vector{dark, stop(0, 0.5F), stop(1, 0.5F), stop(1, 1)}};
    const auto ink = drawing.paint([&](vector_paint& paint) {
        paint.frame = conic ? metal_packed_float3x2{.rows = {{1, 0}, {0, 1}, {0, -8.25F}}} : metal_packed_float3x2{.rows = {{0, 0}, {1 / 16.5F, 0}, {0, 0}}};
        paint.count = static_cast<std::uint32_t>(drawing.stops.size());
        paint.sweep = 1;
        paint.kind = kind;
    });
    drawing.draw(drawing.outline(rectangle(0, 0, 64, 16)), ink);
    const auto pixels = rendered(drawing);
    const auto level = [&](std::size_t row) { return static_cast<double>(pixels[row * 64UZ + 63UZ][0]); };
    const test::Tolerance agrees{.absolute = 0.01};
    CHECK(agrees(level(7), conic ? 1.0 : 0.0));
    CHECK(agrees(level(8), conic ? 0.25 : 0.75));
    CHECK(agrees(level(9), conic ? 0.0 : 1.0));
}

TEST_CASE("Mesh gradients return the color of the patch point under each pixel", "[gpu][vector]") {
    constexpr std::array<simd_float2, 4> corners{{{2, 3}, {30, 1}, {4, 29}, {27, 31}}};
    constexpr simd_float2 bulge{3, 5};
    const auto point = [&](std::size_t index) {
        const simd_float2 along = (corners[index | 1U] - corners[index & 2U]) / 3 + bulge;
        const simd_float2 down = (corners[index | 2U] - corners[index & 1U]) / 3;
        return vector_mesh_point{
            .position = corners[index],
            .leading = corners[index] - along,
            .top = corners[index] - down,
            .trailing = corners[index] + along,
            .bottom = corners[index] + down,
            .color = {static_cast<float>(index & 1U), static_cast<float>(index >> 1U), 0, 1}
        };
    };
    Drawing drawing{.viewport = {32, 32}, .background = {}, .mesh = {point(0), point(1), point(2), point(3)}};
    const auto ink = drawing.paint([](vector_paint& paint) static {
        paint.count = 4;
        paint.columns = 2;
        paint.kind = vector_paint_kind_mesh;
    });
    drawing.draw(drawing.outline(rectangle(0, 0, 32, 32)), ink);
    const auto pixels = rendered(drawing);
    const auto cubic = [](simd_double2 start, simd_double2 leaving, simd_double2 arriving, simd_double2 end, double t) static {
        return start * std::pow(1 - t, 3) + leaving * 3 * t * (1 - t) * (1 - t) + arriving * 3 * t * t * (1 - t) + end * t * t * t;
    };
    const auto surface = [&](double u, double v) {
        const auto& mesh = drawing.mesh;
        const auto edge = [&](std::size_t from, std::size_t to) {
            return cubic(simd_double(mesh[from].position), simd_double(mesh[from].trailing), simd_double(mesh[to].leading), simd_double(mesh[to].position), u);
        };
        const auto side = [&](std::size_t from, std::size_t to) {
            return cubic(simd_double(mesh[from].position), simd_double(mesh[from].bottom), simd_double(mesh[to].top), simd_double(mesh[to].position), v);
        };
        const auto flat = simd_mix(
            simd_mix(simd_double(corners[0]), simd_double(corners[1]), simd_double2{u, u}), simd_mix(simd_double(corners[2]), simd_double(corners[3]), simd_double2{u, u}), simd_double2{v, v});
        return edge(0, 1) * (1 - v) + edge(2, 3) * v + side(0, 2) * (1 - u) + side(1, 3) * u - flat;
    };
    std::ranges::for_each(std::views::indices(256), [&](int at) {
        const int x = 8 + at % 16;
        const int y = 8 + at / 16;
        const auto& color = pixels[static_cast<std::size_t>(y) * 32U + static_cast<std::size_t>(x)];
        const auto found = surface(static_cast<double>(color[0]), static_cast<double>(color[1]));
        CAPTURE(x, y, color[0], color[1]);
        CHECK(simd_distance(found, simd_double2{x + 0.5, y + 0.5}) < 0.01);
    });
}

TEST_CASE("Distance fields ignore outline parts buried in an overlap", "[gpu][vector]") {
    constexpr std::array<simd_double2, 4> ends{{{10, 14}, {54, 40}, {14, 46}, {48, 8}}};
    Drawing drawing{.viewport = {64, 56}, .background = {}};
    const auto lines = std::array{vector_line(simd_float(ends[0]), simd_float(ends[1])), vector_line(simd_float(ends[2]), simd_float(ends[3]))};
    const auto path = drawing.outline(lines, false);
    drawing.contours = {{.first_curve = 0, .curve_count = 1, .closed = 0U, .length = 0}, {.first_curve = 1, .curve_count = 1, .closed = 0U, .length = 0}};
    drawing.draw(path, drawing.solid(1, 1, 1, 1)).stroke = drawing.stroke([](vector_stroke& pen) static {
        pen.width = 8;
        pen.start_cap = pen.end_cap = vector_cap_round;
    });
    const auto rim = std::views::indices(32'000) | std::views::transform([&](int entry) {
        const std::size_t line = entry < 16'000 ? 0U : 1U;
        const int step = entry % 16'000;
        const simd_double2 start = ends[2U * line];
        const simd_double2 end = ends[2U * line + 1U];
        const simd_double2 along = simd_normalize(end - start);
        const simd_double2 across{-along.y, along.x};
        const double length = simd_distance(start, end);
        const double total = 2 * length + 8 * std::numbers::pi;
        const double at = total * step / 16'000;
        const double turn = (at < 2 * length + 4 * std::numbers::pi ? at - 2 * length : at - 2 * length - 4 * std::numbers::pi) / 4;
        return at < length                              ? start + along * at + across * 4
               : at < 2 * length                        ? start + along * (at - length) - across * 4
               : at < 2 * length + 4 * std::numbers::pi ? end + 4 * (along * std::sin(turn) + across * std::cos(turn))
                                                        : start - 4 * (along * std::sin(turn) + across * std::cos(turn));
    });
    const auto depth = [&](simd_double2 at) { return std::min(from_segment(at, ends[0], ends[1]), from_segment(at, ends[2], ends[3])) - 4; };
    const auto outer = rim | std::views::filter([&](simd_double2 at) { return depth(at) > -1e-6; }) | std::ranges::to<std::vector>();
    @autoreleasepool {
        const auto harness = checked(Compute_harness::open());
        auto scene = tiled(harness, drawing);
        auto buffers = scene.resolve_buffers() | std::views::take(5) | std::ranges::to<std::vector>();
        buffers.push_back({.index = 5U, .buffer = checked(harness.upload(std::views::single(vector_distance_request{.shape = 0U, .reach = 40})))});
        const auto extent = checked(harness.read<vector_placement>(scene.placements)).front().outline.extent;
        const auto exposures = uploaded(harness, std::vector<vector_exposure>(scene.segments.length / sizeof(vector_segment)));
        const auto occupied = uploaded(harness, std::vector<std::uint32_t>(std::size_t{extent.x} * extent.y));
        const auto with = [&](std::initializer_list<Buffer_binding> added) {
            auto held = buffers;
            held.append_range(added);
            return held;
        };
        const auto summed = [&](std::uint32_t down) {
            return Step{Dispatch{
                .entry = "vector_occupancy",
                .grid = MTLSizeMake(down != 0U ? extent.x : extent.y, 1, 1),
                .buffers = {buffers[2], buffers[3], buffers[5], {.index = 6U, .buffer = occupied}, {.index = 7U, .buffer = checked(harness.upload(std::views::single(down)))}}
            }};
        };
        scene.steps.push_back(summed(0U));
        scene.steps.push_back(summed(1U));
        scene.steps.emplace_back(Dispatch{
            .entry = "vector_exposures",
            .grid = MTLSizeMake(scene.segments.length / sizeof(vector_segment), 1, 1),
            .buffers = with({{.index = 6U, .buffer = exposures}, {.index = 7U, .buffer = occupied}})
        });
        const auto field = rgba32f_pass(harness,
            Dispatch{
                .entry = "vector_distance",
                .grid = MTLSizeMake(64, 56, 1),
                .buffers = with({{.index = 6U, .buffer = exposures}, {.index = 7U, .buffer = occupied}, {.index = 8U, .buffer = scene.areas}})
            },
            std::move(scene.steps));
        const auto expected = std::views::indices(64 * 56) | std::views::transform([&](int pixel) {
            const int row = pixel / 64;
            const simd_double2 at{pixel % 64 + 0.5, row + 0.5};
            return std::copysign(std::ranges::min(outer | std::views::transform([at](simd_double2 edge) { return simd_distance(at, edge); })), depth(at));
        });
        CHECK_THAT(field | std::views::transform([](const auto& texel) static { return static_cast<double>(texel[0]); }), Catch::Matchers::RangeEquals(expected, test::Tolerance{.absolute = 0.02}));
    }
}

TEST_CASE("Contours of a cone link into one ring per level whose pieces meet exactly", "[gpu][vector]") {
    constexpr std::uint32_t side = 65;
    constexpr simd_double2 center{32.2, 31.7};
    constexpr std::array levels{5.0F, 12.3F, 27.0F};
    const auto cone = std::views::indices(side * side) | std::views::transform([=](std::uint32_t at) {
        const auto row = at / side;
        return static_cast<float>(simd_distance(simd_double2{at % side + 0.5, row + 0.5}, center));
    }) | std::ranges::to<std::vector>();
    @autoreleasepool {
        const auto harness = checked(Compute_harness::open());
        const auto field = checked(harness.texture(MTLSizeMake(side, side, 1), MTLPixelFormatR32Float, MTLTextureUsageShaderRead, std::as_bytes(std::span{cone})));
        constexpr simd_uint2 grid{side - 1U, side - 1U};
        constexpr std::uint32_t capacity = grid.x * grid.y;
        const vector_field_view view{.frame = identity, .channels = {1, 0, 0, 0}, .level_count = levels.size(), .capacity = capacity, .smoothness = 1};
        const auto cells = checked(harness.upload(std::vector<vector_field_cell>(capacity)));
        const auto pieces = checked(harness.upload(std::vector<vector_contour_piece>(capacity)));
        const auto used = checked(harness.upload(std::views::single(0U)));
        const auto curves = checked(harness.upload(std::vector<vector_curve>(capacity)));
        const auto contours = checked(harness.upload(std::vector<vector_contour>(capacity)));
        const std::array tracing{Step{Dispatch{
            .entry = "vector_contours",
            .grid = MTLSizeMake(grid.x, grid.y, 1),
            .buffers = numbered(std::array{checked(harness.upload(std::views::single(view))), checked(harness.upload(levels)), cells, pieces, used, curves, contours}),
            .textures = {{.index = 0U, .texture = field}}
        }}};
        const auto count = checked(harness.run(tracing).and_then([&](const auto&) { return harness.read<std::uint32_t>(used); })).front();
        REQUIRE(count > levels.size());
        REQUIRE(count <= capacity);
        const std::array linking{Step{Dispatch{
            .entry = "vector_contour_links",
            .grid = MTLSizeMake(count, 1, 1),
            .buffers = {{.index = 0U, .buffer = checked(harness.upload(std::views::single(grid)))}, {.index = 2U, .buffer = cells}, {.index = 3U, .buffer = pieces}}
        }}};
        const auto linked = checked(harness.run(linking).and_then([&](const auto&) { return harness.read<vector_contour_piece>(pieces); }));
        const auto traced = checked(harness.read<vector_curve>(curves));
        const auto found = std::span{linked}.first(count);
        REQUIRE(std::ranges::all_of(found, [count](const vector_contour_piece& piece) { return piece.next < count; }));
        CHECK(std::ranges::all_of(std::views::indices(count), [&](std::uint32_t at) { return simd_equal(simd_float2(traced[at].end), simd_float2(traced[found[at].next].start)); }));
        std::ranges::for_each(std::views::indices(levels.size()), [&](std::size_t level) {
            const auto first = static_cast<std::uint32_t>(std::ranges::find(found, level, &vector_contour_piece::level) - found.begin());
            REQUIRE(first < count);
            std::vector<std::uint32_t> ring(static_cast<std::size_t>(std::ranges::count(found, level, &vector_contour_piece::level)), first);
            std::partial_sum(ring.begin(), ring.end(), ring.begin(), [&](std::uint32_t at, std::uint32_t) { return found[at].next; });
            CAPTURE(level, ring.size());
            CHECK(found[ring.back()].next == first);
            CHECK(std::ranges::count(ring, first) == 1);
            CHECK(std::ranges::all_of(ring, [&](std::uint32_t at) {
                const auto& piece = traced[at];
                const simd_double2 middle = (simd_double(simd_float2(piece.start) + simd_float2(piece.end)) + 3 * simd_double(simd_float2(piece.start_control) + simd_float2(piece.end_control))) / 8;
                const auto away = [&](simd_double2 point) { return std::abs(simd_distance(point, center) - static_cast<double>(levels[level])); };
                return away(simd_double(simd_float2(piece.start))) < 0.05 && away(middle) < 0.05;
            }));
        });
    }
}

}
