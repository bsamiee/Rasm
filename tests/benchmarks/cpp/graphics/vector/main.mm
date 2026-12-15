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
#include <tuple>
#include <utility>
#include <variant>
#include <vector>

#include "bench/deterministic_lcg.hpp"
#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "metal/compute.hpp"
#include "metal/gpu_case.hpp"
#include "metal/workload.hpp"

extern "C" {
#include "graphics/shading/primitives.h"
#include "graphics/vector/vector.h"
}

namespace rasm::bench::vector_bench {

namespace {

using test::metal::Commit_mode;
using test::metal::Compute_harness;
using test::metal::Dispatch;
using test::metal::Render_attachment;
using test::metal::Render_draw;
using test::metal::Render_pass;

// --- [TYPES] ---------------------------------------------------------------------------

enum class Vector_path : std::uint8_t {
    compute,
    render,
};

// --- [MODELS] --------------------------------------------------------------------------

struct Scene_data {
    rasm_vector_tile_uniforms uniforms;
    std::vector<rasm_vector_primitive> primitives;
    std::vector<rasm_vector_tile_range> ranges;
    std::vector<rasm_vector_clip_span> clip_spans;
    simd_uint2 tiles;
    std::uint32_t tile_hits;
};

struct Vector_row {
    std::string_view name;
    rasm_vector_fill_rule rule;
    Vector_path path;
    Commit_mode mode{Commit_mode::unmeasured};
    std::span<const std::array<std::int64_t, 2>> sizes;
    std::span<const std::int64_t> paths;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::uint32_t vector_seed = 0x5EC7'2026U;
constexpr std::uint32_t tile_size = 16U;
constexpr std::uint32_t clip_every = 4U;
constexpr std::array<std::array<std::int64_t, 2>, 1> timing_resolutions{std::array<std::int64_t, 2>{1920, 1080}};
constexpr std::array<std::int64_t, 3> path_counts{64, 256, 1024};
constexpr std::array<std::int64_t, 1> timing_path_counts{256};
constexpr simd_float4 background = {0.06F, 0.07F, 0.09F, 1.0F};

constexpr std::array vector_rows{
    Vector_row{.name = "vector/compute/non_zero", .rule = rasm_vector_fill_rule_non_zero, .path = Vector_path::compute, .sizes = resolutions, .paths = path_counts},
    Vector_row{.name = "vector/compute/even_odd", .rule = rasm_vector_fill_rule_even_odd, .path = Vector_path::compute, .sizes = resolutions, .paths = path_counts},
    Vector_row{.name = "vector/render/non_zero", .rule = rasm_vector_fill_rule_non_zero, .path = Vector_path::render, .sizes = resolutions, .paths = path_counts},
    Vector_row{.name = "vector/render/even_odd", .rule = rasm_vector_fill_rule_even_odd, .path = Vector_path::render, .sizes = resolutions, .paths = path_counts},
    Vector_row{
        .name = "vector/pass_timing/compute",
        .rule = rasm_vector_fill_rule_non_zero,
        .path = Vector_path::compute,
        .mode = Commit_mode::pass_timestamps,
        .sizes = timing_resolutions,
        .paths = timing_path_counts,
    },
    Vector_row{
        .name = "vector/stage_timing/render",
        .rule = rasm_vector_fill_rule_non_zero,
        .path = Vector_path::render,
        .mode = Commit_mode::stage_timestamps_precise,
        .sizes = timing_resolutions,
        .paths = timing_path_counts,
    },
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto packed_point(std::uint32_t across_percent, std::uint32_t down_percent, bool curved) noexcept -> std::uint32_t {
    const auto quantized = [](std::uint32_t percent) static { return ((std::min(percent, 100U) * 32'767U) + 50U) / 100U; };
    return quantized(across_percent) | (curved ? 0x8000U : 0U) | (quantized(down_percent) << 16U);
}

constexpr std::array diamond{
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
    packed_point(50U, 2U, false),
};

auto scene_of(Extent extent, std::uint32_t count, rasm_vector_fill_rule rule, std::uint32_t frame) -> Scene_data {
    const rasm_vector_tile_uniforms uniforms{.background_color = background, .viewport_width = extent.width, .viewport_height = extent.height, .tile_size = tile_size, .primitive_count = count};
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
        return rasm_vector_primitive{
            .bounds = simd_make_float4(left, top, side_w, side_h),
            .fill_color = simd_make_float4(red, green, blue, unit(0.45, 0.5)),
            .stroke_color = simd_make_float4(0.1F, 0.12F, 0.14F, 0.9F),
            .molecule_offset = 0U,
            .quad_count = static_cast<std::uint32_t>(diamond.size() / 3U),
            .stroke_width = at % 3U == 0U ? 2.5F : 0.0F,
            .fill_rule = rule,
            .blend_mode = static_cast<std::uint16_t>(at % 7U == 0U ? blending_mode_code_multiply : blending_mode_code_normal),
        };
    }) | std::ranges::to<std::vector>();
    const auto ranges = primitives
                        | std::views::transform([&uniforms](const rasm_vector_primitive& primitive) { return rasm_vector_tiles_covered(primitive.bounds, primitive.stroke_width, uniforms); })
                        | std::ranges::to<std::vector>();
    return Scene_data{
        .uniforms = uniforms,
        .primitives = primitives,
        .ranges = ranges,
        .clip_spans = std::views::indices(count) | std::views::transform([](std::uint32_t at) {
            return rasm_vector_clip_span{.offset = 0U, .count = at % clip_every == 0U ? 1U : 0U};
        }) | std::ranges::to<std::vector>(),
        .tiles = rasm_vector_tile_grid(uniforms),
        .tile_hits = std::ranges::fold_left(ranges | std::views::transform([](const rasm_vector_tile_range& range) { return range.extent.x * range.extent.y; }), 0U, std::plus{}),
    };
}

// --- [WORKLOADS] -----------------------------------------------------------------------

[[gnu::aligned(128)]] auto vector_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context, Vector_row row) -> void {
    const Extent extent = extent_of(state);
    const auto count = static_cast<std::uint32_t>(state.range(2));
    const std::array scenes{scene_of(extent, count, row.rule, 0U), scene_of(extent, count, row.rule, 1U)};
    const Scene_data& opening = scenes.front();
    const std::uint32_t tile_count = opening.tiles.x * opening.tiles.y;
    const std::uint32_t tile_hits = std::max({1U, scenes[0].tile_hits, scenes[1].tile_hits});
    const rasm_vector_clip clip{
        .bounds =
            simd_make_float4(static_cast<float>(extent.width) * 0.1F, static_cast<float>(extent.height) * 0.1F, static_cast<float>(extent.width) * 0.8F, static_cast<float>(extent.height) * 0.8F),
        .molecule_offset = 0U,
        .quad_count = static_cast<std::uint32_t>(diamond.size() / 3U),
        .fill_rule = row.rule,
        .opacity = 1.0F,
    };
    const MTLTextureUsage usage = MTLTextureUsageShaderRead | (row.path == Vector_path::render ? MTLTextureUsageRenderTarget : MTLTextureUsageShaderWrite);
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(uploaded(harness, std::array{opening.uniforms}),
            uploaded(harness, scenes[0].primitives),
            uploaded(harness, scenes[1].primitives),
            uploaded(harness, scenes[0].ranges),
            uploaded(harness, scenes[1].ranges),
            uploaded(harness, diamond),
            uploaded(harness, opening.clip_spans),
            uploaded(harness, std::array{clip}),
            harness.buffer(NSUInteger{tile_count * sizeof(rasm_vector_tile_bin)}),
            harness.buffer(NSUInteger{tile_hits * sizeof(std::uint32_t)}),
            harness.texture(MTLSizeMake(extent.width, extent.height, 1), MTLPixelFormatRGBA16Float, usage))
            .transform([&](const auto& bound) {
                const auto& [uniforms, primitives_a, primitives_b, ranges_a, ranges_b, molecules, spans, clips, bins, indices, output] = bound;
                const auto compute_frame = [&](id<MTLBuffer> primitives, id<MTLBuffer> ranges) -> std::vector<Step> {
                    return {
                        Dispatch{
                            .entry = "vector_tile_bins",
                            .buffers = {{.index = 0, .buffer = uniforms}, {.index = 1, .buffer = ranges}, {.index = 2, .buffer = bins}, {.index = 3, .buffer = indices}},
                            .threadgroups = MTLSizeMake(opening.tiles.x, opening.tiles.y, 1U),
                            .pass_label = "tile_bins",
                        },
                        Dispatch{
                            .entry = "vector_resolve_compute",
                            .grid = MTLSizeMake(extent.width, extent.height, 1U),
                            .buffers =
                                {
                                    {.index = 0, .buffer = uniforms},
                                    {.index = 1, .buffer = primitives},
                                    {.index = 2, .buffer = molecules},
                                    {.index = 3, .buffer = bins},
                                    {.index = 4, .buffer = indices},
                                    {.index = 5, .buffer = spans},
                                    {.index = 6, .buffer = clips},
                                },
                            .textures = {{.index = 0, .texture = output}},
                            .pass_label = "resolve",
                        },
                    };
                };
                const auto render_frame = [&](id<MTLBuffer> primitives) -> std::vector<Step> {
                    return {
                        Render_pass{
                            .label = "vector_render",
                            .colors = {Render_attachment{.texture = output,
                                .clear =
                                    MTLClearColorMake(static_cast<double>(background.x), static_cast<double>(background.y), static_cast<double>(background.z), static_cast<double>(background.w))}},
                            .draws =
                                {
                                    Render_draw{
                                        .vertex_entry = "vector_quad_vertex",
                                        .fragment_entry = "vector_resolve_fragment",
                                        .vertex_buffers = {{.index = 0, .buffer = uniforms}, {.index = 1, .buffer = primitives}},
                                        .fragment_buffers = {{.index = 1, .buffer = primitives}, {.index = 2, .buffer = molecules}, {.index = 5, .buffer = spans}, {.index = 6, .buffer = clips}},
                                        .write_masks = {MTLColorWriteMaskAll},
                                        .primitive = MTLPrimitiveTypeTriangleStrip,
                                        .vertex_count = 4U,
                                        .instance_count = count,
                                    },
                                },
                        },
                    };
                };
                return Gpu_workload{
                    .frames = row.path == Vector_path::compute ? std::vector{compute_frame(primitives_a, ranges_a), compute_frame(primitives_b, ranges_b)}
                                                               : std::vector{render_frame(primitives_a), render_frame(primitives_b)},
                    .output = output,
                    .pixels = extent.pixels(),
                    .bytes = (extent.pixels() * 4U * sizeof(_Float16)) + (count * sizeof(rasm_vector_primitive)),
                    .complexity = extent.pixels() * count,
                    .mode = row.mode,
                };
            });
    });
}

auto register_vector_benchmarks() -> void {
    const auto context = open_context(RASM_VECTOR_METALLIB, std::ref(std::chrono::steady_clock::now));
    std::ranges::for_each(
        vector_rows, [&](const Vector_row& row) { sized_with_param(*benchmark::RegisterBenchmark(std::string{row.name}, vector_case, context, row), "paths", row.paths, row.sizes); });
}

}

}

auto rasm::bench::register_benchmarks() -> void {
    record_gpu_context();
    vector_bench::register_vector_benchmarks();
}
