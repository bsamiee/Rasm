#import <Metal/Metal.h>
#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>
#include <simd/simd.h>

#include <algorithm>
#include <array>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <initializer_list>
#include <limits>
#include <memory>
#include <random>
#include <ranges>
#include <span>
#include <string>
#include <utility>
#include <vector>

#include "bench/runner.hpp"
#include "data/outcomes/traversal.hpp"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/primitives.h"
#include "graphics/vector/drawings.h"
#include "graphics/vector/paints.h"
#include "graphics/vector/paths.h"
#include "graphics/vector/tiles.h"
#include "graphics/vector/windows.h"
#include "metal/compute.hpp"
#include "metal/runner.hpp"

namespace bench {

namespace {

using test::metal::Commit_mode;
using test::metal::Compute_harness;
using test::metal::Dispatch;
using test::metal::Fill;
using test::metal::Render_pass;
using test::metal::Step;

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::uint32_t vector_seed = 0x5EC7'2026U;
constexpr std::uint32_t mask_every = 4U;

constexpr std::array<Extent, 3> resolutions{Extent{.width = 512U, .height = 512U}, Extent{.width = 1920U, .height = 1080U}, Extent{.width = 3840U, .height = 2160U}};
constexpr std::array<std::int64_t, 3> path_counts{64, 256, 1024};
constexpr std::array<std::int64_t, 3> tile_sizes{8, 16, 32};
constexpr auto timing_resolutions = std::span{resolutions}.subspan<resolutions.size() / 2, 1>();
constexpr auto timing_path_counts = std::span{path_counts}.subspan<path_counts.size() / 2, 1>();
constexpr auto fixed_tile_sizes = std::span{tile_sizes}.subspan<0, 1>();
constexpr simd_float4 background = {0.06F, 0.07F, 0.09F, 1.0F};

// --- [TYPES] ---------------------------------------------------------------------------

enum class Raster_pipeline : std::uint8_t { compute, render };

struct Drawing {
    std::vector<vector_shape> shapes;
    std::vector<vector_paint> paints;
    std::vector<vector_stroke> strokes;
    std::vector<vector_placement> placements;
    vector_storage storage{};
    std::uint32_t max_tile_layers{};
};

struct Shared_buffers {
    id<MTLBuffer> curves;
    id<MTLBuffer> contours;
    id<MTLBuffer> spans;
    id<MTLBuffer> unused;
    id<MTLTexture> output;
};

struct Scene_buffers {
    id<MTLBuffer> sizing_view;
    id<MTLBuffer> view;
    id<MTLBuffer> shapes;
    id<MTLBuffer> placements;
    id<MTLBuffer> tiles;
    id<MTLBuffer> segments;
    id<MTLBuffer> bins;
    id<MTLBuffer> references;
    id<MTLBuffer> paints;
    id<MTLBuffer> strokes;
    id<MTLBuffer> rows;
    id<MTLBuffer> row_shapes;
    id<MTLBuffer> pieces;
    id<MTLBuffer> piece_capacity;
    id<MTLBuffer> arcs;
    id<MTLBuffer> arc_capacity;
    id<MTLBuffer> totals;
    id<MTLBuffer> dense_tiles;
    id<MTLBuffer> areas;
    id<MTLBuffer> dense_capacity;
    id<MTLBuffer> colors;
    std::vector<id<MTLBuffer>> requests{};
    std::vector<Dispatch> coverage_passes{};
};

// --- [FIXTURES] ------------------------------------------------------------------------

// --- [DRAWINGS]

constexpr std::array<simd_float2, 9> diamond{{{0.5F, 0.02F}, {0.95F, 0.15F}, {0.98F, 0.5F}, {0.85F, 0.95F}, {0.5F, 0.98F}, {0.05F, 0.85F}, {0.02F, 0.5F}, {0.15F, 0.05F}, {0.5F, 0.02F}}};

auto diamond_curves() -> std::vector<vector_curve> { return diamond | std::views::adjacent_transform<3>(vector_quadratic) | std::views::stride(2) | std::ranges::to<std::vector>(); }

auto make_drawing(vector_view view, std::uint32_t count, std::uint32_t frame) -> Drawing {
    const auto width = static_cast<float>(view.width);
    const auto height = static_cast<float>(view.height);
    std::mt19937 engine{vector_seed ^ (frame * 0x9E37'79B9U) ^ count ^ view.width};
    const auto unit = [&engine](double low, double span) { return static_cast<float>(std::uniform_real_distribution<>{low, low + span}(engine)); };
    Drawing drawing;
    const auto shape = [](simd_float4 box, std::uint32_t paint) static {
        return vector_shape{
            .transform = {.rows = {{box.z, 0}, {0, box.w}, {box.x, box.y}}},
            .bounds = {0, 0, 1, 1},
            .first_curve = 0U,
            .curve_count = 4U,
            .stroke = vector_none,
            .paint = paint,
            .mask = vector_none,
            .over = vector_none,
            .fill_rule = vector_fill_rule_non_zero,
            .blend_mode = static_cast<std::uint16_t>(blending_mode_code_normal),
            .drawn = 1U
        };
    };
    const auto solid = [&](simd_float4 color) {
        drawing.paints.emplace_back().tint = color;
        return static_cast<std::uint32_t>(drawing.paints.size() - 1U);
    };
    auto& pen = drawing.strokes.emplace_back();
    pen.width = 2.5F;
    pen.start_cap = pen.end_cap = vector_cap_round;
    pen.join = vector_join_round;
    pen.space = vector_width_space_pixels;
    const auto outline = solid(simd_float4{0.1F, 0.12F, 0.14F, 0.9F});
    drawing.shapes.push_back(shape(simd_float4{width * 0.1F, height * 0.1F, width * 0.8F, height * 0.8F}, vector_none));
    drawing.shapes.front().drawn = 0U;
    std::ranges::for_each(std::views::indices(count), [&](std::uint32_t at) {
        const float side_w = width * unit(0.04, 0.16);
        const float side_h = height * unit(0.04, 0.16);
        const simd_float4 box{unit(0.0, 1.0) * std::max(1.0F, width - side_w), unit(0.0, 1.0) * std::max(1.0F, height - side_h), side_w, side_h};
        auto body = shape(box, solid(simd_float4{unit(0.15, 0.8), unit(0.15, 0.8), unit(0.15, 0.8), unit(0.45, 0.5)}));
        body.fill_rule = at % 2U == 0U ? vector_fill_rule_non_zero : vector_fill_rule_even_odd;
        body.blend_mode = static_cast<std::uint16_t>(at % 7U == 0U ? blending_mode_code_multiply : blending_mode_code_normal);
        body.mask = at % mask_every == 0U ? 0U : vector_none;
        body.over = at % 3U == 0U ? static_cast<std::uint32_t>(drawing.shapes.size()) : vector_none;
        auto line = shape(box, outline);
        line.stroke = 0U;
        line.drawn = 0U;
        at % 3U == 0U ? drawing.shapes.append_range(std::array{line, body}) : drawing.shapes.append_range(std::array{body});
    });
    view.shape_count = static_cast<std::uint32_t>(drawing.shapes.size());
    drawing.placements.resize(drawing.shapes.size());
    drawing.storage = std::ranges::fold_left(std::views::indices(view.shape_count), vector_storage{}, [&](vector_storage before, std::uint32_t index) {
        return vector_arranged(view, drawing.shapes.data(), drawing.strokes.data(), drawing.placements.data(), before, index);
    });
    const auto grid = vector_tile_grid(view);
    std::vector<std::uint32_t> changes((grid.x + 1UZ) * (grid.y + 1UZ));
    drawing.max_tile_layers = vector_deepest_tile(view, drawing.shapes.data(), drawing.placements.data(), changes.data());
    return drawing;
}

// --- [RASTER_PASSES]

auto bind_buffers(std::initializer_list<id<MTLBuffer>> buffers) -> std::vector<test::metal::Buffer_binding> {
    return std::views::enumerate(buffers) | std::views::transform([](const auto& entry) static {
        const auto& [index, buffer] = entry;
        return test::metal::Buffer_binding{.index = static_cast<NSUInteger>(index), .buffer = buffer};
    }) | std::ranges::to<std::vector>();
}

auto list_pieces(const Shared_buffers& shared, const Scene_buffers& scene, std::uint32_t curves) -> Dispatch {
    return {
        .entry = "vector_pieces",
        .grid = MTLSizeMake(curves, 1U, 1U),
        .buffers = bind_buffers(
            {scene.sizing_view,
                scene.shapes,
                scene.placements,
                scene.totals,
                scene.pieces,
                shared.curves,
                shared.contours,
                shared.spans,
                scene.strokes,
                shared.unused,
                shared.unused,
                shared.unused,
                scene.piece_capacity}),
        .pass_label = "pieces"
    };
}

auto trace_arcs(const Shared_buffers& shared, const Scene_buffers& scene, std::uint32_t curves) -> Dispatch {
    return {
        .entry = "vector_arcs",
        .grid = MTLSizeMake(curves, 1U, 1U),
        .buffers = bind_buffers(
            {scene.sizing_view,
                scene.shapes,
                scene.placements,
                scene.totals,
                scene.arcs,
                shared.curves,
                shared.contours,
                shared.spans,
                scene.strokes,
                scene.pieces,
                shared.unused,
                shared.unused,
                scene.arc_capacity}),
        .pass_label = "arcs"
    };
}

auto place_segments(const Shared_buffers& shared, const Scene_buffers& scene, id<MTLBuffer> view, std::string label) -> Dispatch {
    return {
        .entry = "vector_segments",
        .grid = MTLSizeMake(scene.arcs.length / sizeof(vector_arc), 1U, 1U),
        .buffers = bind_buffers({view, shared.unused, scene.placements, scene.tiles, scene.segments, scene.arcs, scene.totals}),
        .pass_label = std::move(label)
    };
}

auto sizing_passes(const Shared_buffers& shared, const Scene_buffers& scene, std::uint32_t curves, std::uint32_t shapes) -> std::vector<Step> {
    return {
        Fill{.buffer = scene.tiles, .value = 0U},
        Fill{.buffer = scene.totals, .value = 0U},
        list_pieces(shared, scene, curves),
        trace_arcs(shared, scene, curves),
        place_segments(shared, scene, scene.sizing_view, "segment_counts"),
        Dispatch{
            .entry = "vector_tiles",
            .buffers =
                {{.index = 2U, .buffer = scene.placements},
                    {.index = 3U, .buffer = scene.tiles},
                    {.index = 4U, .buffer = scene.totals},
                    {.index = 5U, .buffer = scene.dense_tiles},
                    {.index = 6U, .buffer = scene.dense_capacity}},
            .threadgroups = MTLSizeMake(shapes, 1U, 1U),
            .pass_label = "tiles"
        }
    };
}

auto raster_passes(const Shared_buffers& shared, const Scene_buffers& scene, const vector_view& view, std::uint32_t curves, Raster_pipeline pipeline) -> std::vector<Step> {
    const auto grid = vector_tile_grid(view);
    const auto resolve =
        bind_buffers({scene.view, scene.shapes, scene.placements, scene.tiles, scene.segments, scene.bins, scene.references, scene.paints, shared.unused, shared.unused, shared.unused, scene.areas});
    auto steps = sizing_passes(shared, scene, curves, view.shape_count);
    steps.emplace_back(place_segments(shared, scene, scene.view, "segments"));
    steps.append_range(scene.coverage_passes | std::views::transform([](const Dispatch& pass) static { return Step{pass}; }));
    const auto compute = [&] {
        const test::metal::Buffer_binding rows{.index = 8U, .buffer = scene.rows};
        const test::metal::Buffer_binding row_shapes{.index = 9U, .buffer = scene.row_shapes};
        steps.emplace_back(
            Dispatch{.entry = "vector_tile_rows", .buffers = {resolve[0], resolve[1], resolve[2], rows, row_shapes}, .threadgroups = MTLSizeMake(grid.y, 1U, 1U), .pass_label = "tile_rows"});
        steps.emplace_back(Dispatch{
            .entry = "vector_tile_bins",
            .grid = MTLSizeMake(grid.x, grid.y, 1U),
            .buffers = {resolve[0], resolve[1], resolve[2], resolve[3], resolve[5], resolve[6], resolve[7], rows, row_shapes},
            .simd_rows = true,
            .pass_label = "tile_bins"
        });
        std::ranges::for_each(scene.requests, [&](id<MTLBuffer> request) {
            auto buffers = resolve;
            buffers.push_back({.index = 12U, .buffer = scene.colors});
            buffers.push_back({.index = 13U, .buffer = request});
            steps.emplace_back(Dispatch{
                .entry = "vector_resolve_masked",
                .grid = MTLSizeMake(view.width, view.height, 1U),
                .buffers = std::move(buffers),
                .textures = {{.index = 0, .texture = shared.output}},
                .pass_label = "resolve"
            });
        });
    };
    const auto render = [&] {
        steps.emplace_back(Render_pass{
            .label = "vector_render",
            .colors = {{.texture = shared.output, .clear = MTLClearColorMake(double(background.x), double(background.y), double(background.z), double(background.w))}},
            .draws = {
                {.vertex_entry = "vector_quad_vertex",
                    .fragment_entry = "vector_resolve_fragment",
                    .vertex_buffers = {resolve[0], resolve[1], resolve[2]},
                    .fragment_buffers = {resolve[0], resolve[1], resolve[2], resolve[3], resolve[4], resolve[7], resolve[8], resolve[9], resolve[10], resolve[11]},
                    .primitive = MTLPrimitiveTypeTriangleStrip,
                    .vertex_count = 4U,
                    .instance_count = view.shape_count}
            }
        });
    };
    pipeline == Raster_pipeline::compute ? compute() : render();
    return steps;
}

auto prepare_raster_passes(const Compute_harness& harness, const Shared_buffers& shared, vector_view view, const Drawing& drawing, Raster_pipeline pipeline)
    -> std::expected<std::vector<Step>, test::metal::Compute_error> {
    const auto grid = vector_tile_grid(view);
    view.shape_count = static_cast<std::uint32_t>(drawing.shapes.size());
    const auto bound = [&](id<MTLBuffer> sizing_view,
                           id<MTLBuffer> shapes,
                           id<MTLBuffer> placements,
                           id<MTLBuffer> tiles,
                           id<MTLBuffer> bins,
                           id<MTLBuffer> references,
                           id<MTLBuffer> paints,
                           id<MTLBuffer> strokes,
                           id<MTLBuffer> rows,
                           id<MTLBuffer> row_shapes,
                           id<MTLBuffer> pieces,
                           id<MTLBuffer> piece_capacity,
                           id<MTLBuffer> arcs,
                           id<MTLBuffer> arc_capacity,
                           id<MTLBuffer> totals,
                           id<MTLBuffer> dense_tiles,
                           id<MTLBuffer> dense_capacity,
                           id<MTLBuffer> colors,
                           std::vector<id<MTLBuffer>> requests) {
        return Scene_buffers{
            .sizing_view = sizing_view,
            .view = sizing_view,
            .shapes = shapes,
            .placements = placements,
            .tiles = tiles,
            .segments = shared.unused,
            .bins = bins,
            .references = references,
            .paints = paints,
            .strokes = strokes,
            .rows = rows,
            .row_shapes = row_shapes,
            .pieces = pieces,
            .piece_capacity = piece_capacity,
            .arcs = arcs,
            .arc_capacity = arc_capacity,
            .totals = totals,
            .dense_tiles = dense_tiles,
            .areas = shared.unused,
            .dense_capacity = dense_capacity,
            .colors = colors,
            .requests = std::move(requests)
        };
    };
    constexpr std::uint32_t arcs_a_curve = 64U;
    const auto capacity = std::max(arcs_a_curve * drawing.storage.curves, 1U);
    const auto layers = vector_resolve_layers(vector_resolve_kind_masked);
    const auto passes = std::max((drawing.max_tile_layers + layers - 1U) / layers, 1U);
    return lift(bound,
        harness.upload(std::array{view}),
        harness.upload(drawing.shapes),
        harness.upload(drawing.placements),
        harness.upload(std::vector<vector_tile>(drawing.storage.tiles + 1UZ)),
        harness.buffer(std::size_t{grid.x} * grid.y * sizeof(vector_tile_bin)),
        harness.buffer(std::max<std::size_t>(drawing.storage.references, 1U) * sizeof(vector_tile_reference)),
        harness.upload(drawing.paints),
        harness.upload(drawing.strokes),
        harness.buffer(grid.y * sizeof(vector_tile_row)),
        harness.buffer(std::max<std::size_t>(drawing.storage.row_shapes, 1U) * sizeof(std::uint32_t)),
        harness.buffer(std::max(std::size_t{drawing.storage.curves}, 1UZ) * sizeof(vector_piece)),
        harness.upload(std::array{drawing.storage.curves}),
        harness.buffer(std::size_t{capacity} * sizeof(vector_arc)),
        harness.upload(std::array{capacity}),
        harness.upload(std::array{vector_totals{}}),
        harness.buffer((drawing.storage.tiles + 1UZ) * sizeof(vector_tile_reference)),
        harness.upload(std::array{drawing.storage.tiles + 1U}),
        harness.buffer(std::size_t{view.width} * view.height * sizeof(simd_float4)),
        data::outcomes::traverse(std::views::indices(passes) | std::views::transform([&](std::uint32_t pass) {
            return harness.upload(std::array{vector_resolve_request{.first = pass * layers, .last = pass + 1U == passes ? 1U : 0U}});
        })))
        .and_then([&](Scene_buffers scene) {
            return harness.run(sizing_passes(shared, scene, drawing.storage.curves, view.shape_count))
                .and_then([&](const auto&) { return harness.read<vector_totals>(scene.totals); })
                .and_then([&](const std::vector<vector_totals>& result) {
                    const auto totals = result.front();
                    view.segment_capacity = totals.segments + 1U;
                    const std::size_t texels = std::size_t{view.tile_size} * view.tile_size;
                    return lift(
                        [&](id<MTLBuffer> raster_view, id<MTLBuffer> segments, id<MTLBuffer> areas, id<MTLBuffer> checkpoints, std::vector<id<MTLBuffer>> coverage_requests) {
                            scene.view = raster_view;
                            scene.segments = segments;
                            scene.areas = areas;
                            scene.coverage_passes = std::views::enumerate(coverage_requests) | std::views::transform([&](const auto& indexed) {
                                const auto& [round, parameters] = indexed;
                                const auto request = vector_dense_at(totals, drawing.storage.tiles + 1U, static_cast<std::uint32_t>(round));
                                const auto work = vector_dense_grid(view, totals, request);
                                return Dispatch{
                                    .entry = "vector_dense_areas",
                                    .grid = MTLSizeMake(work.x, work.y, work.z),
                                    .buffers = bind_buffers({scene.view, scene.shapes, scene.placements, scene.tiles, scene.segments, scene.dense_tiles, areas, checkpoints, parameters}),
                                    .pass_label = "dense_areas"
                                };
                            }) | std::ranges::to<std::vector>();
                            return raster_passes(shared, scene, view, drawing.storage.curves, pipeline);
                        },
                        harness.upload(std::array{view}),
                        harness.buffer(std::size_t{view.segment_capacity} * sizeof(vector_segment)),
                        harness.buffer(std::max(texels * totals.coverage, 1UZ) * sizeof(std::uint32_t)),
                        harness.buffer(std::max(texels * vector_sample_rows * vector_sample_columns * totals.checkpoints, 1UZ) * sizeof(std::int32_t)),
                        data::outcomes::traverse(std::views::indices(vector_dense_rounds(totals))
                                                 | std::views::transform([&](std::uint32_t round) { return harness.upload(std::array{vector_dense_at(totals, drawing.storage.tiles + 1U, round)}); })));
                });
        });
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto rasterize(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context, Raster_pipeline pipeline, Commit_mode mode) -> void {
    @autoreleasepool {
        const Extent extent = extent_of(state);
        const auto count = static_cast<std::uint32_t>(state.range(2));
        const vector_view view{
            .transform = {.c0 = {.x = 1, .y = 0, .z = 0}, .c1 = {.x = 0, .y = 1, .z = 0}, .c2 = {.x = 0, .y = 0, .z = 1}},
            .background = background,
            .width = extent.width,
            .height = extent.height,
            .tile_size = static_cast<std::uint32_t>(state.range(3)),
            .shape_count = 0U,
            .segment_capacity = 0U,
            .tolerance = 0x1p-9F,
            .dither = 0,
            .encoding = metal_display_encoding_linear_srgb
        };
        run_workload(state, context, [&](const Compute_harness& harness) {
            const auto curves = diamond_curves();
            const vector_contour contour{.first_curve = 0U, .curve_count = static_cast<std::uint32_t>(curves.size()), .closed = 1U};
            std::vector<vector_span> measured(curves.size());
            vector_paths_measure(curves.data(), contour.curve_count, &contour, 1U, 0U, matrix_identity_float3x3, measured.data());
            const std::array scenes{make_drawing(view, count, 0U), make_drawing(view, count, 1U)};
            const MTLTextureUsage usage = MTLTextureUsageShaderRead | (pipeline == Raster_pipeline::render ? MTLTextureUsageRenderTarget : MTLTextureUsageShaderWrite);
            const auto shared = lift(
                [](id<MTLBuffer> held, id<MTLBuffer> contours, id<MTLBuffer> spans, id<MTLBuffer> unused, id<MTLTexture> output) {
                    return Shared_buffers{.curves = held, .contours = contours, .spans = spans, .unused = unused, .output = output};
                },
                harness.upload(curves),
                harness.upload(std::array{contour}),
                harness.upload(measured),
                harness.upload(std::array<std::uint32_t, 64>{}),
                harness.texture(extent.size(), MTLPixelFormatRGBA16Float, usage));
            return shared.and_then([&](const Shared_buffers& held) {
                return data::outcomes::traverse(scenes | std::views::transform([&](const Drawing& scene) {
                    return prepare_raster_passes(harness, held, view, scene, pipeline);
                })).transform([&](std::vector<std::vector<Step>> commands) { return Gpu_workload{.frames = std::move(commands), .output = held.output, .mode = mode}; });
            });
        });
    }
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_benchmarks() -> void {
    @autoreleasepool {
        record_gpu_context();
        const auto context = open_context(std::ref(std::chrono::steady_clock::now));
        const auto register_case =
            [&](const std::string& name, Raster_pipeline pipeline, Commit_mode mode, std::span<const Extent> sizes, std::span<const std::int64_t> paths, std::span<const std::int64_t> tiles) {
                sized(*benchmark::RegisterBenchmark(name, rasterize, context, pipeline, mode), sizes, Parameter{.name = "paths", .values = paths}, Parameter{.name = "tile_size", .values = tiles});
            };
        register_case("vector/compute", Raster_pipeline::compute, Commit_mode::unmeasured, resolutions, path_counts, tile_sizes);
        register_case("vector/render", Raster_pipeline::render, Commit_mode::unmeasured, resolutions, path_counts, fixed_tile_sizes);
        register_case("vector/pass_timing/compute", Raster_pipeline::compute, Commit_mode::pass_timestamps, timing_resolutions, timing_path_counts, fixed_tile_sizes);
        register_case("vector/stage_timing/render", Raster_pipeline::render, Commit_mode::stage_timestamps_precise, timing_resolutions, timing_path_counts, fixed_tile_sizes);
    }
}

}
