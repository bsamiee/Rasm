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
#include <filesystem>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <vector>

#include "bench/deterministic_lcg.hpp"
#include "bench/runner.hpp"
#include "metal/compute.hpp"
#include "metal/runner.hpp"

extern "C" {
#include "graphics/shading/primitives.h"
#include "graphics/vector/vector.h"
}

namespace bench {

namespace {

using test::metal::Commit_mode;
using test::metal::Compute_harness;
using test::metal::Dispatch;
using test::metal::Render_attachment;
using test::metal::Render_draw;
using test::metal::Render_pass;
using test::metal::Step;

// --- [TYPES] ---------------------------------------------------------------------------

enum class Vector_path : std::uint8_t { compute, render };

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::uint32_t vector_seed = 0x5EC7'2026U;
constexpr std::uint32_t clip_every = 4U;

constexpr std::array<Extent, 3> resolutions{Extent{.width = 512U, .height = 512U}, Extent{.width = 1920U, .height = 1080U}, Extent{.width = 3840U, .height = 2160U}};
constexpr std::array<Extent, 1> timing_resolutions{Extent{.width = 1920U, .height = 1080U}};
constexpr std::array<std::int64_t, 3> path_counts{64, 256, 1024};
constexpr std::array<std::int64_t, 1> timing_path_counts{256};
constexpr std::array<std::int64_t, 3> tile_sizes{8, 16, 32};
constexpr std::array<std::int64_t, 1> fixed_tile_sizes{16};
constexpr simd_float4 background = {0.06F, 0.07F, 0.09F, 1.0F};

// --- [MODELS] --------------------------------------------------------------------------

struct Scene_data {
    vector_tile_uniforms uniforms;
    std::vector<vector_primitive> primitives;
    std::vector<vector_tile_range> ranges;
    std::vector<vector_clip_span> clip_spans;
    simd_uint2 tiles;
    std::uint32_t tile_hits;
};

struct Vector_row {
    std::string_view name;
    std::span<const Extent> sizes;
    std::span<const std::int64_t> paths;
    std::span<const std::int64_t> tiles;
    Vector_path path;
    Commit_mode mode{Commit_mode::unmeasured};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto packed_point(std::uint32_t across_percent, std::uint32_t down_percent, bool curved) noexcept -> std::uint32_t {
    const auto quantized = [](std::uint32_t percent) static { return ((std::min(percent, 100U) * 32'767U) + 50U) / 100U; };
    return quantized(across_percent) | (curved ? 0x8000U : 0U) | (quantized(down_percent) << 16U);
}

constexpr auto diamond_points() noexcept -> std::array<std::uint32_t, 12> {
    return {
        packed_point(50U, 2U, false),
        packed_point(95U, 15U, true),
        packed_point(98U, 50U, false),
        packed_point(98U, 50U, false),
        packed_point(85U, 95U, true),
        packed_point(50U, 98U, false),
        packed_point(50U, 98U, false),
        packed_point(5U, 85U, true),
        packed_point(2U, 50U, false),
        packed_point(2U, 50U, false),
        packed_point(15U, 5U, true),
        packed_point(50U, 2U, false)
    };
}

auto scene_of(Extent extent, std::uint32_t count, std::uint32_t tile_size, std::uint32_t frame) -> Scene_data {
    constexpr auto diamond = diamond_points();
    const vector_tile_uniforms uniforms{.background_color = background, .viewport_width = extent.width, .viewport_height = extent.height, .tile_size = tile_size, .primitive_count = count};
    Deterministic_lcg lcg{vector_seed ^ (frame * 0x9E37'79B9U) ^ count ^ extent.width};
    const auto unit = [&lcg](double low, double span) { return static_cast<float>(low + (span * lcg.next_unit())); };
    const auto primitives = std::views::indices(count) | std::views::transform([&](std::uint32_t at) {
        const float side_w = static_cast<float>(extent.width) * unit(0.04, 0.16);
        const float side_h = static_cast<float>(extent.height) * unit(0.04, 0.16);
        const float left = unit(0.0, 1.0) * std::max(1.0F, static_cast<float>(extent.width) - side_w);
        const float top = unit(0.0, 1.0) * std::max(1.0F, static_cast<float>(extent.height) - side_h);
        const float red = unit(0.15, 0.8);
        const float green = unit(0.15, 0.8);
        const float blue = unit(0.15, 0.8);
        return vector_primitive{
            .bounds = simd_make_float4(left, top, side_w, side_h),
            .fill_color = simd_make_float4(red, green, blue, unit(0.45, 0.5)),
            .stroke_color = simd_make_float4(0.1F, 0.12F, 0.14F, 0.9F),
            .point_offset = 0U,
            .quad_count = static_cast<std::uint32_t>(diamond.size() / 3U),
            .stroke_width = at % 3U == 0U ? 2.5F : 0.0F,
            .fill_rule = at % 2U == 0U ? vector_fill_rule_non_zero : vector_fill_rule_even_odd,
            .blend_mode = static_cast<std::uint16_t>(at % 7U == 0U ? blending_mode_code_multiply : blending_mode_code_normal),
            .fill_image = {},
            .stroke_image = {}
        };
    }) | std::ranges::to<std::vector>();
    const auto ranges = primitives
                        | std::views::transform([&uniforms](const vector_primitive& primitive) { return vector_tiles_covered(primitive.bounds, primitive.stroke_width, uniforms); })
                        | std::ranges::to<std::vector>();
    return Scene_data{
        .uniforms = uniforms,
        .primitives = primitives,
        .ranges = ranges,
        .clip_spans = std::views::indices(count) | std::views::transform([](std::uint32_t at) {
            return vector_clip_span{.offset = 0U, .count = at % clip_every == 0U ? 1U : 0U};
        }) | std::ranges::to<std::vector>(),
        .tiles = vector_tile_grid(uniforms),
        .tile_hits = std::ranges::fold_left(ranges | std::views::transform([](const vector_tile_range& range) { return range.extent.x * range.extent.y; }), 0U, std::plus{})
    };
}

[[gnu::aligned(128)]] auto vector_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context, Vector_row row) -> void {
    constexpr auto diamond = diamond_points();
    const Extent extent = extent_of(state);
    const auto count = static_cast<std::uint32_t>(state.range(2));
    const auto tile_size = static_cast<std::uint32_t>(state.range(3));
    const std::array scenes{scene_of(extent, count, tile_size, 0U), scene_of(extent, count, tile_size, 1U)};
    const Scene_data& opening = scenes.front();
    const std::uint32_t tile_count = opening.tiles.x * opening.tiles.y;
    const std::uint32_t tile_hits = std::max({1U, scenes[0].tile_hits, scenes[1].tile_hits});
    const vector_clip clip{
        .bounds =
            simd_make_float4(static_cast<float>(extent.width) * 0.1F, static_cast<float>(extent.height) * 0.1F, static_cast<float>(extent.width) * 0.8F, static_cast<float>(extent.height) * 0.8F),
        .point_offset = 0U,
        .quad_count = static_cast<std::uint32_t>(diamond.size() / 3U),
        .opacity = 1.0F,
        .fill_rule = vector_fill_rule_non_zero
    };
    const MTLTextureUsage usage = MTLTextureUsageShaderRead | (row.path == Vector_path::render ? MTLTextureUsageRenderTarget : MTLTextureUsageShaderWrite);
    run_workload(state, context, [&](const Compute_harness& harness) {
        return lift(
            [&](id<MTLBuffer> uniforms,
                id<MTLBuffer> primitives_a,
                id<MTLBuffer> primitives_b,
                id<MTLBuffer> ranges_a,
                id<MTLBuffer> ranges_b,
                id<MTLBuffer> points,
                id<MTLBuffer> spans,
                id<MTLBuffer> clips,
                id<MTLBuffer> bins,
                id<MTLBuffer> indices,
                id<MTLTexture> output) {
                const auto compute_frame = [&](id<MTLBuffer> primitives, id<MTLBuffer> ranges) -> std::vector<Step> {
                    return {
                        Dispatch{
                            .entry = "vector_tile_bins",
                            .grid = MTLSizeMake(opening.tiles.x, opening.tiles.y, 1U),
                            .buffers = {{.index = 0, .buffer = uniforms}, {.index = 1, .buffer = ranges}, {.index = 2, .buffer = bins}, {.index = 3, .buffer = indices}},
                            .simd_rows = true,
                            .pass_label = "tile_bins"
                        },
                        Dispatch{
                            .entry = "vector_resolve_compute",
                            .grid = extent.size(),
                            .buffers =
                                {{.index = 0, .buffer = uniforms},
                                    {.index = 1, .buffer = primitives},
                                    {.index = 2, .buffer = points},
                                    {.index = 3, .buffer = bins},
                                    {.index = 4, .buffer = indices},
                                    {.index = 5, .buffer = spans},
                                    {.index = 6, .buffer = clips}},
                            .textures = {{.index = 0, .texture = output}},
                            .pass_label = "resolve"
                        }
                    };
                };
                const auto render_frame = [&](id<MTLBuffer> primitives) -> std::vector<Step> {
                    return {Render_pass{
                        .label = "vector_render",
                        .colors = {Render_attachment{
                            .texture = output,
                            .clear = MTLClearColorMake(static_cast<double>(background.x), static_cast<double>(background.y), static_cast<double>(background.z), static_cast<double>(background.w))
                        }},
                        .draws = {Render_draw{
                            .vertex_entry = "vector_quad_vertex",
                            .fragment_entry = "vector_resolve_fragment",
                            .vertex_buffers = {{.index = 0, .buffer = uniforms}, {.index = 1, .buffer = primitives}},
                            .fragment_buffers = {{.index = 1, .buffer = primitives}, {.index = 2, .buffer = points}, {.index = 5, .buffer = spans}, {.index = 6, .buffer = clips}},
                            .primitive = MTLPrimitiveTypeTriangleStrip,
                            .vertex_count = 4U,
                            .instance_count = count
                        }}
                    }};
                };
                const std::size_t base_bytes = (extent.pixels() * 4U * sizeof(_Float16)) + (count * sizeof(vector_primitive));
                const std::size_t tiling_bytes = (count * sizeof(vector_tile_range)) + (tile_count * sizeof(vector_tile_bin) * 2U) + (tile_hits * sizeof(std::uint32_t) * 2U);
                return Gpu_workload{
                    .frames = row.path == Vector_path::compute ? std::vector{compute_frame(primitives_a, ranges_a), compute_frame(primitives_b, ranges_b)}
                                                               : std::vector{render_frame(primitives_a), render_frame(primitives_b)},
                    .output = output,
                    .pixels = extent.pixels(),
                    .bytes = row.path == Vector_path::compute ? base_bytes + tiling_bytes : base_bytes,
                    .complexity = extent.pixels() * count,
                    .mode = row.mode
                };
            },
            harness.upload(std::array{opening.uniforms}),
            harness.upload(scenes[0].primitives),
            harness.upload(scenes[1].primitives),
            harness.upload(scenes[0].ranges),
            harness.upload(scenes[1].ranges),
            harness.upload(diamond),
            harness.upload(opening.clip_spans),
            harness.upload(std::array{clip}),
            harness.buffer(NSUInteger{tile_count * sizeof(vector_tile_bin)}),
            harness.buffer(NSUInteger{tile_hits * sizeof(std::uint32_t)}),
            harness.texture(extent.size(), MTLPixelFormatRGBA16Float, usage));
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_benchmarks() -> void {
    record_gpu_context();
    constexpr std::array rows{
        Vector_row{.name = "vector/compute", .sizes = resolutions, .paths = path_counts, .tiles = tile_sizes, .path = Vector_path::compute},
        Vector_row{.name = "vector/render", .sizes = resolutions, .paths = path_counts, .tiles = fixed_tile_sizes, .path = Vector_path::render},
        Vector_row{
            .name = "vector/pass_timing/compute",
            .sizes = timing_resolutions,
            .paths = timing_path_counts,
            .tiles = fixed_tile_sizes,
            .path = Vector_path::compute,
            .mode = Commit_mode::pass_timestamps
        },
        Vector_row{
            .name = "vector/stage_timing/render",
            .sizes = timing_resolutions,
            .paths = timing_path_counts,
            .tiles = fixed_tile_sizes,
            .path = Vector_path::render,
            .mode = Commit_mode::stage_timestamps_precise
        }
    };
    const auto context = open_context(VECTOR_METALLIB, std::ref(std::chrono::steady_clock::now));
    std::ranges::for_each(rows, [&](const Vector_row& row) {
        sized(*benchmark::RegisterBenchmark(std::string{row.name}, vector_case, context, row),
            row.sizes,
            Parameter{.name = "paths", .values = row.paths},
            Parameter{.name = "tile_size", .values = row.tiles});
    });
}

}
