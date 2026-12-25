#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>
#include <simd/simd.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <numbers>
#include <numeric>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "catch2/tolerance.hpp"
#include "metal/compute_harness.hpp"

#include "graphics/shading/blend.h"
#include "graphics/shading/primitives.h"
#include "graphics/vector/contours.h"
#include "graphics/vector/paints.h"
#include "graphics/vector/paths.h"

namespace {

using test::metal::Buffer_binding;
using test::metal::checked;
using test::metal::Compute_harness;
using test::metal::Dispatch;
using test::metal::Render_pass;
using test::metal::rgba32f_pass;
using test::metal::Step;

// --- [VALUES] --------------------------------------------------------------------------

constexpr double half_tolerance = 0.0005;
constexpr double lattice_tolerance = 0.012;

// --- [TYPES] ---------------------------------------------------------------------------

using Pixels = std::vector<std::array<float, 4>>;

enum class Pipeline : std::uint8_t { compute, render };

struct Outline {
    std::uint32_t first;
    std::uint32_t count;
    simd_float4 bounds;
};

struct Drawing {
    simd_uint2 viewport{};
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
        contours.push_back({.first_curve = first, .curve_count = count, .closed = closed ? 1U : 0U, .length = 0});
        const auto grown = [](simd_float4 box, const vector_curve& piece) static {
            const std::array<simd_float2, 4> points{piece.start, piece.start_control, piece.end_control, piece.end};
            return std::ranges::fold_left(points, box, [](simd_float4 held, simd_float2 at) static { return simd_make_float4(simd_min(held.xy, at), simd_max(held.zw, at)); });
        };
        constexpr float limit = std::numeric_limits<float>::infinity();
        return {.first = first, .count = count, .bounds = std::ranges::fold_left(pieces, simd_float4{limit, limit, -limit, -limit}, grown)};
    }

    auto paint(simd_float4 tint) -> std::uint32_t {
        paints.push_back({.tint = tint, .kind = vector_paint_kind_solid});
        return static_cast<std::uint32_t>(paints.size() - 1U);
    }

    auto draw(const Outline& path, std::uint32_t ink, Blending_mode_code mode = blending_mode_code_normal, vector_fill_rule rule = vector_fill_rule_non_zero) -> vector_shape& {
        return shapes.emplace_back(vector_shape{
            .transform = {.rows = {{1, 0}, {0, 1}, {0, 0}}},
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

    auto stroke(vector_stroke pen) -> std::uint32_t {
        strokes.push_back(pen);
        return static_cast<std::uint32_t>(strokes.size() - 1U);
    }

    auto view() const -> vector_view {
        return {.transform = {.c0 = {1, 0, 0}, .c1 = {0, 1, 0}, .c2 = {0, 0, 1}},
            .background = background,
            .width = viewport.x,
            .height = viewport.y,
            .tile_size = tile_size,
            .shape_count = static_cast<std::uint32_t>(shapes.size()),
            .segment_capacity = 0,
            .tolerance = 0x1p-9F,
            .dither = 0,
            .encoding = metal_display_encoding_linear_srgb};
    }
};

struct Tiled_scene {
    vector_storage storage{};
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
    std::vector<Step> steps{};

    auto resolve_buffers() const -> std::vector<Buffer_binding> {
        const std::array held{view, shapes, placements, tiles, segments, bins, references, paints, stops, mesh};
        return std::views::enumerate(held) | std::views::transform([](const auto& entry) static {
            const auto& [index, buffer] = entry;
            return Buffer_binding{.index = static_cast<NSUInteger>(index), .buffer = buffer};
        }) | std::ranges::to<std::vector>();
    }
};

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr auto polygon = [](std::span<const simd_float2> corners) static {
    return std::views::indices(corners.size()) | std::views::transform([corners](std::size_t at) { return vector_line(corners[at], corners[(at + 1U) % corners.size()]); })
           | std::ranges::to<std::vector>();
};

constexpr auto rectangle = [](simd_float4 box) static {
    const std::array<simd_float2, 4> corners{{{box.x, box.y}, {box.x + box.z, box.y}, {box.x + box.z, box.y + box.w}, {box.x, box.y + box.w}}};
    return polygon(corners);
};

constexpr auto polyline = [](std::span<const simd_float2> points) static { return points | std::views::adjacent_transform<2>(vector_line) | std::ranges::to<std::vector>(); };

constexpr auto coverage = [](float pixel, float start, float end) static { return std::max(0.0F, std::min(pixel + 1, end) - std::max(pixel, start)); };

template <typename Values>
auto uploaded(const Compute_harness& harness, const Values& values) -> id<MTLBuffer> {
    using Value = std::ranges::range_value_t<Values>;
    return values.empty() ? checked(harness.upload(std::views::single(Value{}))) : checked(harness.upload(values));
}

auto tiled(const Compute_harness& harness, const Drawing& drawing) -> Tiled_scene {
    auto view = drawing.view();
    const vector_scene records{.strokes = drawing.strokes.data(), .widths = drawing.widths.data(), .shapes = drawing.shapes.data()};
    std::vector<vector_placement> placements(drawing.shapes.size());
    const auto storage = vector_arrange(&view, &records, placements.data());
    const auto grid = vector_tile_grid(view);
    const auto curves = uploaded(harness, drawing.curves);
    const auto contours = uploaded(harness, drawing.contours);
    const auto stations = uploaded(harness, std::vector<vector_station>(drawing.curves.size()));
    const auto strokes = uploaded(harness, drawing.strokes);
    const auto dashes = uploaded(harness, drawing.dashes);
    const auto widths = uploaded(harness, drawing.widths);
    Tiled_scene scene{
        .storage = storage,
        .shapes = uploaded(harness, drawing.shapes),
        .placements = uploaded(harness, placements),
        .tiles = uploaded(harness, std::vector<vector_tile>(storage.tiles)),
        .bins = uploaded(harness, std::vector<vector_tile_bin>(std::size_t{grid.x} * grid.y)),
        .references = uploaded(harness, std::vector<vector_tile_reference>(storage.references)),
        .paints = uploaded(harness, drawing.paints),
        .stops = uploaded(harness, drawing.stops),
        .mesh = uploaded(harness, drawing.mesh)
    };
    const auto traced = [&](std::uint32_t capacity) {
        view.segment_capacity = capacity;
        scene.view = checked(harness.upload(std::views::single(view)));
        scene.segments = uploaded(harness, std::vector<vector_segment>(capacity));
        const std::array held{scene.view, scene.shapes, scene.placements, scene.tiles, scene.segments, curves, contours, stations, strokes, dashes, widths};
        return Dispatch{
            .entry = "vector_outline", .grid = MTLSizeMake(storage.curves, 1, 1), .buffers = std::views::enumerate(held) | std::views::transform([](const auto& entry) static {
                const auto& [index, buffer] = entry;
                return Buffer_binding{.index = static_cast<NSUInteger>(index), .buffer = buffer};
            }) | std::ranges::to<std::vector>()
        };
    };
    const std::array counting{Step{Dispatch{.entry = "vector_measure",
                                  .buffers = {{.index = 0U, .buffer = contours}, {.index = 1U, .buffer = curves}, {.index = 2U, .buffer = stations}},
                                  .threadgroups = MTLSizeMake(drawing.contours.size(), 1, 1)}},
        Step{traced(0U)}};
    const auto used = checked(harness.run(counting).and_then([&](const auto&) { return harness.read<vector_tile>(scene.tiles); })).front().segment;
    scene.steps = {Step{test::metal::Fill{.buffer = scene.tiles, .value = 0U}},
        Step{traced(used + 1U)},
        Step{Dispatch{.entry = "vector_backdrop",
            .buffers = {{.index = 2U, .buffer = scene.placements}, {.index = 3U, .buffer = scene.tiles}},
            .threadgroups = MTLSizeMake(drawing.shapes.size(), 1, 1)}},
        Step{Dispatch{.entry = "vector_tile_bins",
            .grid = MTLSizeMake(grid.x, grid.y, 1),
            .buffers = {{.index = 0U, .buffer = scene.view},
                {.index = 1U, .buffer = scene.shapes},
                {.index = 2U, .buffer = scene.placements},
                {.index = 3U, .buffer = scene.tiles},
                {.index = 5U, .buffer = scene.bins},
                {.index = 6U, .buffer = scene.references},
                {.index = 7U, .buffer = scene.paints}},
            .simd_rows = true}}};
    return scene;
}

auto rendered(const Drawing& drawing, Pipeline pipeline = Pipeline::compute) -> Pixels {
    @autoreleasepool {
        const auto harness = checked(Compute_harness::open());
        auto scene = tiled(harness, drawing);
        const auto extent = MTLSizeMake(drawing.viewport.x, drawing.viewport.y, 1);
        const auto compute = [&] { return rgba32f_pass(harness, Dispatch{.entry = "vector_resolve_compute", .grid = extent, .buffers = scene.resolve_buffers()}, std::move(scene.steps)); };
        const auto render = [&] {
            const auto target = checked(harness.texture(extent, MTLPixelFormatRGBA32Float, MTLTextureUsageRenderTarget));
            const simd_float4 clear = drawing.background;
            const auto buffers = scene.resolve_buffers();
            scene.steps.emplace_back(Render_pass{
                .label = "vector_render",
                .colors = {{.texture = target,
                    .clear = MTLClearColorMake(
                        static_cast<double>(clear.x * clear.w), static_cast<double>(clear.y * clear.w), static_cast<double>(clear.z * clear.w), static_cast<double>(clear.w))}},
                .draws = {{.vertex_entry = "vector_quad_vertex",
                    .fragment_entry = "vector_resolve_fragment",
                    .vertex_buffers = {buffers[0], buffers[2]},
                    .fragment_buffers = {buffers[0], buffers[1], buffers[2], buffers[3], buffers[4], buffers[7], buffers[8], buffers[9]},
                    .primitive = MTLPrimitiveTypeTriangleStrip,
                    .vertex_count = 4U,
                    .instance_count = drawing.shapes.size()}}
            });
            return checked(harness.run(scene.steps).and_then([&](const auto&) { return harness.read_texture<std::array<float, 4>>(target); }));
        };
        return pipeline == Pipeline::compute ? compute() : render();
    }
}

template <typename Inside>
auto supersampled(simd_uint2 viewport, Inside inside) -> std::vector<double> {
    constexpr int side = 32;
    return std::views::indices(viewport.x * viewport.y) | std::views::transform([=](std::uint32_t pixel) {
        const auto inked = std::ranges::count_if(std::views::indices(side * side), [=](int sample) {
            const double x = pixel % viewport.x + (sample % side + 0.5) / side;
            const double y = pixel / viewport.x + (sample / side + 0.5) / side;
            return inside(simd_double2{x, y});
        });
        return static_cast<double>(inked) / (side * side);
    }) | std::ranges::to<std::vector>();
}

auto check_alpha(const Pixels& pixels, const std::vector<double>& expected, double tolerance) -> void {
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
    const auto box = drawing.outline(rectangle({edge, 4, 8, 8}));
    drawing.draw(box, drawing.paint({1, 0, 0, 0.5F})).over = 1U;
    auto& line = drawing.draw(box, drawing.paint({0, 1, 0, 0.5F}));
    line.stroke = drawing.stroke({.width = width, .miter_limit = 4, .join = vector_join_miter});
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
    drawing.draw(drawing.outline(polygon(star)), drawing.paint({1, 1, 1, 1}), blending_mode_code_normal, rule);
    const auto winding = [&](simd_double2 at) {
        const auto crossed = std::views::indices(star.size()) | std::views::transform([&](std::size_t index) {
            const simd_double2 a = simd_double(star[index]);
            const simd_double2 b = simd_double(star[(index + 1U) % star.size()]);
            const bool spans = (a.y <= at.y) != (b.y <= at.y);
            return spans && a.x + (at.y - a.y) / (b.y - a.y) * (b.x - a.x) < at.x ? (a.y < b.y ? 1 : -1) : 0;
        });
        const int total = std::ranges::fold_left(crossed, 0, std::plus{});
        return rule == vector_fill_rule_even_odd ? total % 2 != 0 : total != 0;
    };
    check_alpha(rendered(drawing), supersampled(drawing.viewport, winding), 0.04);
}

TEST_CASE("Strokes drawn over themselves cover each point once, level runs included", "[gpu][vector]") {
    const std::array<simd_float2, 4> bend{{{2, 7.1F}, {11.4F, 8.47F}, {20, 8.47F}, {29, 12}}};
    const auto passes = GENERATE(1U, 2U, 3U);
    CAPTURE(passes);
    Drawing drawing{.viewport = {32, 16}, .background = {}};
    const auto pieces = polyline(bend);
    const auto there = std::views::repeat(pieces, passes) | std::views::join | std::ranges::to<std::vector>();
    const auto first = drawing.outline(there, false);
    drawing.contours = std::views::indices(passes) | std::views::transform([](std::uint32_t pass) static { return vector_contour{.first_curve = 3U * pass, .curve_count = 3U}; })
                       | std::ranges::to<std::vector>();
    drawing.draw(first, drawing.paint({1, 1, 1, 1})).stroke = drawing.stroke({.width = 2.2F, .start_cap = vector_cap_round, .end_cap = vector_cap_round, .join = vector_join_round});
    const auto inside = [&](simd_double2 at) {
        return std::ranges::any_of(bend | std::views::adjacent<2>, [at](const auto& ends) { return from_segment(at, simd_double(std::get<0>(ends)), simd_double(std::get<1>(ends))) <= 1.1; });
    };
    check_alpha(rendered(drawing), supersampled(drawing.viewport, inside), 0.04);
}

TEST_CASE("Dashes keep their arc length around a circle", "[gpu][vector]") {
    constexpr float radius = 20;
    constexpr float handle = 0.551915F * radius;
    constexpr simd_float2 center{24.3F, 23.8F};
    const auto at = [=](float x, float y) { return center + simd_float2{x, y}; };
    const std::array quarters{vector_cubic(at(radius, 0), at(radius, handle), at(handle, radius), at(0, radius)),
        vector_cubic(at(0, radius), at(-handle, radius), at(-radius, handle), at(-radius, 0)),
        vector_cubic(at(-radius, 0), at(-radius, -handle), at(-handle, -radius), at(0, -radius)),
        vector_cubic(at(0, -radius), at(handle, -radius), at(radius, -handle), at(radius, 0))};
    constexpr double period = 2 * std::numbers::pi * radius / 12;
    Drawing drawing{.viewport = {48, 48}, .background = {}, .dashes = {static_cast<float>(period * 0.6), static_cast<float>(period * 0.4)}};
    drawing.draw(drawing.outline(quarters), drawing.paint({1, 1, 1, 1})).stroke = drawing.stroke({.width = 5, .dash_count = 2});
    const auto inside = [=](simd_double2 point) {
        const simd_double2 from = point - simd_double(center);
        const double turn = std::atan2(from.y, from.x) / (2 * std::numbers::pi);
        const double phase = 12 * (turn < 0 ? turn + 1 : turn);
        return std::abs(simd_length(from) - radius) <= 2.5 && phase - std::floor(phase) < 0.6;
    };
    check_alpha(rendered(drawing), supersampled(drawing.viewport, inside), 0.05);
}

TEST_CASE("Masks multiply their opacity over the area all shapes share", "[gpu][vector]") {
    const auto pipeline = GENERATE(Pipeline::compute, Pipeline::render);
    const float opacity = GENERATE(0.0F, 0.375F, 1.0F);
    CAPTURE(pipeline, opacity);
    Drawing drawing{.viewport = {12, 8}};
    const auto body = drawing.outline(rectangle({0, 0, 12, 8}));
    const auto across = drawing.outline(rectangle({2.25F, 0, 6, 8}));
    const auto down = drawing.outline(rectangle({0, 1.25F, 12, 4}));
    drawing.draw(body, drawing.paint({1, 0, 0, 0.5F})).mask = 1U;
    auto& first = drawing.draw(across, drawing.paint({1, 1, 1, opacity}));
    first.drawn = 0U;
    first.mask = 2U;
    drawing.draw(down, drawing.paint({1, 1, 1, 0.5F})).drawn = 0U;
    const auto pixels = rendered(drawing, pipeline);
    const auto expected = std::views::indices(96) | std::views::transform([=](int index) {
        const float shared = coverage(static_cast<float>(index % 12), 2.25F, 8.25F) * coverage(static_cast<float>(index / 12), 1.25F, 5.25F);
        const float red = 0.25F * opacity * shared;
        return std::array{red, 0.0F, (1 - red) / 4, red + (1 - red) / 4};
    }) | std::ranges::to<std::vector>();
    CHECK_THAT(pixels | std::views::join, Catch::Matchers::RangeEquals(expected | std::views::join, test::Tolerance{.absolute = lattice_tolerance}));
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
        drawing.draw(drawing.outline(rectangle(box(layer))), drawing.paint({value, value, value, layer % 3U == 0U ? 1.0F : 0.5F}));
    });
    const auto expected = std::views::indices(viewport.x * viewport.y) | std::views::transform([&](std::uint32_t pixel) {
        return std::ranges::fold_left(std::views::indices(layers), 0.0F, [&](float under, std::uint32_t layer) {
            const simd_float4 at = box(layer);
            const auto x = static_cast<float>(pixel % viewport.x);
            const auto y = static_cast<float>(pixel / viewport.x);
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
    drawing.draw(drawing.outline(rectangle({0, 0, 64, 64})), drawing.paint({1, 0, 0, 0.25F}), blending_mode_code_dissolve);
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
    drawing.paints.push_back({.frame = {.rows = {{0.0625F, 0}, {0, 0.0625F}, {-1.25F, -1.25F}}},
        .tint = {1, 1, 1, 1},
        .focus = focus,
        .focus_radius = static_cast<float>(focus_radius),
        .count = 2,
        .across = metal_wrap_mode_code_clamp,
        .kind = vector_paint_kind_radial,
        .interpolation = vector_interpolation_encoded});
    drawing.draw(drawing.outline(rectangle({0, 0, 40, 40})), 0U);
    const auto pixels = rendered(drawing);
    std::ranges::for_each(std::views::indices(1600UZ), [&](std::size_t index) {
        const simd_double2 at = (simd_double2{static_cast<double>(index % 40UZ), static_cast<double>(index / 40UZ)} + 0.5) * 0.0625 - 1.25;
        const auto outside = [&](double t) { return simd_distance(at, simd_double(focus) * (1 - t)) - (focus_radius + t * (1 - focus_radius)); };
        const double level = pixels[index][0];
        CAPTURE(index, level);
        CHECK((pixels[index][3] < 0.999F || level <= 0.02 || level >= 0.98 || std::abs(outside(level)) < 0.01));
    });
}

TEST_CASE("Mesh gradients return the color of the patch point under each pixel", "[gpu][vector]") {
    constexpr std::array<simd_float2, 4> corners{{{2, 3}, {30, 1}, {4, 29}, {27, 31}}};
    constexpr simd_float2 bulge{3, 5};
    const auto point = [&](std::size_t index) {
        const simd_float2 along = (corners[index | 1U] - corners[index & 2U]) / 3 + bulge;
        const simd_float2 down = (corners[index | 2U] - corners[index & 1U]) / 3;
        return vector_mesh_point{.position = corners[index],
            .leading = corners[index] - along,
            .top = corners[index] - down,
            .trailing = corners[index] + along,
            .bottom = corners[index] + down,
            .color = {static_cast<float>(index & 1U), static_cast<float>(index >> 1U), 0, 1}};
    };
    Drawing drawing{.viewport = {32, 32}, .background = {}, .mesh = {point(0), point(1), point(2), point(3)}};
    drawing.paints.push_back({.frame = {.rows = {{1, 0}, {0, 1}, {0, 0}}},
        .tint = {1, 1, 1, 1},
        .count = 4,
        .columns = 2,
        .across = metal_wrap_mode_code_clamp,
        .kind = vector_paint_kind_mesh,
        .interpolation = vector_interpolation_encoded});
    drawing.draw(drawing.outline(rectangle({0, 0, 32, 32})), 0U);
    const auto pixels = rendered(drawing);
    const auto cubic = [](simd_double2 a, simd_double2 b, simd_double2 c, simd_double2 d, double t) static {
        return a * std::pow(1 - t, 3) + b * 3 * t * (1 - t) * (1 - t) + c * 3 * t * t * (1 - t) + d * t * t * t;
    };
    const auto surface = [&](double u, double v) {
        const auto& mesh = drawing.mesh;
        const auto edge = [&](std::size_t from, std::size_t to) {
            return cubic(simd_double(mesh[from].position), simd_double(mesh[from].trailing), simd_double(mesh[to].leading), simd_double(mesh[to].position), u);
        };
        const auto side = [&](std::size_t from, std::size_t to) {
            return cubic(simd_double(mesh[from].position), simd_double(mesh[from].bottom), simd_double(mesh[to].top), simd_double(mesh[to].position), v);
        };
        const auto flat = simd_mix(simd_mix(simd_double(corners[0]), simd_double(corners[1]), simd_double2{u, u}), simd_mix(simd_double(corners[2]), simd_double(corners[3]), simd_double2{u, u}), simd_double2{v, v});
        return edge(0, 1) * (1 - v) + edge(2, 3) * v + side(0, 2) * (1 - u) + side(1, 3) * u - flat;
    };
    std::ranges::for_each(std::views::cartesian_product(std::views::iota(8, 24), std::views::iota(8, 24)), [&](const auto& at) {
        const auto [x, y] = at;
        const auto& color = pixels[static_cast<std::size_t>(y * 32 + x)];
        const auto found = surface(color[0], color[1]);
        CAPTURE(x, y, color[0], color[1]);
        CHECK(simd_distance(found, simd_double2{x + 0.5, y + 0.5}) < 0.01);
    });
}

TEST_CASE("Distance fields ignore outline parts buried in an overlap", "[gpu][vector]") {
    constexpr std::array<simd_double2, 4> ends{{{10, 14}, {54, 40}, {14, 46}, {48, 8}}};
    Drawing drawing{.viewport = {64, 56}, .background = {}};
    const auto lines = std::array{vector_line(simd_float(ends[0]), simd_float(ends[1])), vector_line(simd_float(ends[2]), simd_float(ends[3]))};
    const auto path = drawing.outline(lines, false);
    drawing.contours = {{.first_curve = 0, .curve_count = 1}, {.first_curve = 1, .curve_count = 1}};
    drawing.draw(path, drawing.paint({1, 1, 1, 1})).stroke = drawing.stroke({.width = 8, .start_cap = vector_cap_round, .end_cap = vector_cap_round});
    const auto rim = std::views::cartesian_product(std::views::indices(2UZ), std::views::indices(16'000)) | std::views::transform([&](const auto& entry) {
        const auto [line, step] = entry;
        const simd_double2 a = ends[2U * line];
        const simd_double2 b = ends[2U * line + 1U];
        const simd_double2 along = simd_normalize(b - a);
        const simd_double2 across{-along.y, along.x};
        const double length = simd_distance(a, b);
        const double total = 2 * length + 8 * std::numbers::pi;
        const double at = total * step / 16'000;
        const double turn = (at < 2 * length + 4 * std::numbers::pi ? at - 2 * length : at - 2 * length - 4 * std::numbers::pi) / 4;
        return at < length ? a + along * at + across * 4 : at < 2 * length ? a + along * (at - length) - across * 4
               : at < 2 * length + 4 * std::numbers::pi                    ? b + 4 * (along * std::sin(turn) + across * std::cos(turn))
                                                                           : a - 4 * (along * std::sin(turn) + across * std::cos(turn));
    });
    const auto depth = [&](simd_double2 at) { return std::min(from_segment(at, ends[0], ends[1]), from_segment(at, ends[2], ends[3])) - 4; };
    const auto outer = rim | std::views::filter([&](simd_double2 at) { return depth(at) > -1e-6; }) | std::ranges::to<std::vector>();
    @autoreleasepool {
        const auto harness = checked(Compute_harness::open());
        auto scene = tiled(harness, drawing);
        auto buffers = scene.resolve_buffers() | std::views::take(5) | std::ranges::to<std::vector>();
        buffers.push_back({.index = 5U, .buffer = checked(harness.upload(std::views::single(vector_distance_request{.shape = 0U, .reach = 40})))});
        const auto field = rgba32f_pass(harness, Dispatch{.entry = "vector_distance", .grid = MTLSizeMake(64, 56, 1), .buffers = std::move(buffers)}, std::move(scene.steps));
        const auto expected = std::views::indices(64 * 56) | std::views::transform([&](int pixel) {
            const simd_double2 at{pixel % 64 + 0.5, pixel / 64 + 0.5};
            return std::copysign(std::ranges::min(outer | std::views::transform([at](simd_double2 edge) { return simd_distance(at, edge); })), depth(at));
        });
        CHECK_THAT(field | std::views::transform([](const auto& texel) static { return static_cast<double>(texel[0]); }), Catch::Matchers::RangeEquals(expected, test::Tolerance{.absolute = 0.02}));
    }
}

TEST_CASE("Contours join into one closed ring for each level of a cone", "[gpu][vector]") {
    constexpr std::uint32_t side = 65;
    constexpr simd_double2 center{32.2, 31.7};
    constexpr std::array levels{5.0F, 12.3F, 27.0F};
    const auto cone = std::views::indices(side * side) | std::views::transform([=](std::uint32_t at) {
        return static_cast<float>(simd_distance(simd_double2{at % side + 0.5, at / side + 0.5}, center));
    }) | std::ranges::to<std::vector>();
    @autoreleasepool {
        const auto harness = checked(Compute_harness::open());
        const auto field = checked(harness.texture(MTLSizeMake(side, side, 1), MTLPixelFormatR32Float, MTLTextureUsageShaderRead, std::as_bytes(std::span{cone})));
        constexpr std::uint32_t cells = (side - 1U) * (side - 1U);
        const auto table = checked(harness.upload(std::vector<vector_field_cell>(cells)));
        const auto pieces = checked(harness.upload(std::vector<vector_contour_piece>(cells)));
        const auto used = checked(harness.upload(std::views::single(0U)));
        const vector_field_view view{.frame = {.rows = {{1, 0}, {0, 1}, {0, 0}}}, .channels = {1, 0, 0, 0}, .level_count = levels.size(), .capacity = cells, .smoothness = 1};
        const std::array steps{Step{Dispatch{.entry = "vector_contours",
            .grid = MTLSizeMake(side - 1U, side - 1U, 1),
            .buffers = {{.index = 0U, .buffer = checked(harness.upload(std::views::single(view)))},
                {.index = 1U, .buffer = checked(harness.upload(levels))},
                {.index = 2U, .buffer = table},
                {.index = 3U, .buffer = pieces},
                {.index = 4U, .buffer = used}},
            .textures = {{.index = 0U, .texture = field}}}}};
        const auto count = checked(harness.run(steps).and_then([&](const auto&) { return harness.read<std::uint32_t>(used); })).front();
        const auto found = checked(harness.read<vector_contour_piece>(pieces));
        const auto held = checked(harness.read<vector_field_cell>(table));
        const vector_contour_pieces unjoined{.pieces = found.data(), .cells = held.data(), .piece_count = count, .columns = side - 1U, .rows = side - 1U};
        std::vector<vector_curve> curves(count);
        std::vector<vector_contour> contours(count);
        std::vector<std::uint32_t> ranks(count);
        std::vector<std::uint8_t> visited(count);
        REQUIRE(vector_contours_joined(&unjoined, curves.data(), contours.data(), ranks.data(), visited.data()) == levels.size());
        std::ranges::for_each(std::views::indices(levels.size()), [&](std::size_t ring) {
            const auto contour = contours[ring];
            const auto pieces_of = std::span{curves}.subspan(contour.first_curve, contour.curve_count);
            CAPTURE(ring);
            CHECK(contour.closed == 1U);
            CHECK(std::ranges::all_of(pieces_of, [&](const vector_curve& piece) {
                const simd_double2 middle = (simd_double(simd_float2(piece.start) + simd_float2(piece.end)) + 3 * simd_double(simd_float2(piece.start_control) + simd_float2(piece.end_control))) / 8;
                const double level = levels[ranks[ring]];
                return std::abs(simd_distance(simd_double(simd_float2(piece.start)), center) - level) < 0.05 && std::abs(simd_distance(middle, center) - level) < 0.05;
            }));
        });
    }
}

}
