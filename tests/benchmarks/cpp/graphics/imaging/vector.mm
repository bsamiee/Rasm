#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>
#include <simd/simd.h>

#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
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
#include "metal/pipeline_metrics.hpp"

extern "C" {
#include "graphics/shading/primitives.h"
#include "graphics/vector/vector.h"
}

namespace rasm::bench::vector_bench {

namespace {

using test::metal::Commit_mode;
using test::metal::Compute_error;
using test::metal::Compute_harness;
using test::metal::Dispatch;
using test::metal::Pipeline_inspector;
using test::metal::Render_attachment;
using test::metal::Render_draw;
using test::metal::Render_pass;

// --- [TYPES] ---------------------------------------------------------------------------

enum class Vector_path : std::uint8_t {
    tiling,
    compute,
    render,
};

// --- [MODELS] --------------------------------------------------------------------------

struct Extent {
    std::uint32_t width;
    std::uint32_t height;

    constexpr auto pixels() const noexcept -> std::size_t { return std::size_t{width} * height; }
};

struct Bench_context {
    Compute_harness harness;
    Pipeline_inspector inspector;
    std::function<std::chrono::steady_clock::time_point()> clock;
};

struct Scene_data {
    rasm_vector_tile_uniforms uniforms;
    std::vector<rasm_vector_primitive> primitives;
    std::vector<rasm_vector_tile_range> ranges;
    std::vector<std::uint32_t> molecules;
    std::vector<rasm_vector_clip_span> clip_spans;
    std::vector<rasm_vector_clip> clips;
    std::uint32_t tiles_x;
    std::uint32_t tiles_y;
    std::uint32_t max_tile_indices;
};

struct Vector_row {
    std::string_view name;
    rasm_vector_fill_rule rule;
    Vector_path path;
    Commit_mode mode;
    bool clipped;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::uint32_t vector_seed = 0x5EC7'2026U;
constexpr std::uint32_t default_tile_size = 16U;
constexpr std::size_t half_texel_bytes = 4U * sizeof(_Float16);
constexpr std::array<std::array<std::int64_t, 2>, 3> resolutions{
    std::array<std::int64_t, 2>{512, 512},
    std::array<std::int64_t, 2>{1920, 1080},
    std::array<std::int64_t, 2>{3840, 2160},
};
constexpr std::array<std::array<std::int64_t, 2>, 1> full_hd_only{std::array<std::int64_t, 2>{1920, 1080}};
constexpr std::array<std::int64_t, 3> path_counts{64, 256, 1024};
constexpr std::array<std::int64_t, 1> timing_path_counts{256};

constexpr std::array<Vector_row, 7> vector_rows{
    Vector_row{.name = "vector/tiling", .rule = rasm_vector_fill_rule_non_zero, .path = Vector_path::tiling, .mode = Commit_mode::unmeasured, .clipped = false},
    Vector_row{.name = "vector/compute/non_zero", .rule = rasm_vector_fill_rule_non_zero, .path = Vector_path::compute, .mode = Commit_mode::unmeasured, .clipped = true},
    Vector_row{.name = "vector/compute/even_odd", .rule = rasm_vector_fill_rule_even_odd, .path = Vector_path::compute, .mode = Commit_mode::unmeasured, .clipped = false},
    Vector_row{.name = "vector/render/non_zero", .rule = rasm_vector_fill_rule_non_zero, .path = Vector_path::render, .mode = Commit_mode::unmeasured, .clipped = true},
    Vector_row{.name = "vector/render/even_odd", .rule = rasm_vector_fill_rule_even_odd, .path = Vector_path::render, .mode = Commit_mode::unmeasured, .clipped = false},
    Vector_row{.name = "vector/pass_timing/compute", .rule = rasm_vector_fill_rule_non_zero, .path = Vector_path::compute, .mode = Commit_mode::pass_timestamps, .clipped = true},
    Vector_row{.name = "vector/stage_timing/render", .rule = rasm_vector_fill_rule_non_zero, .path = Vector_path::render, .mode = Commit_mode::stage_timestamps_precise, .clipped = true},
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto pack_point16(float coord_x, float coord_y, bool curved) noexcept -> std::uint32_t {
    const auto qx = static_cast<std::uint32_t>(std::round(std::clamp(coord_x, 0.0F, 1.0F) * 32767.0F)) & 0x7FFFU;
    const auto qy = static_cast<std::uint32_t>(std::round(std::clamp(coord_y, 0.0F, 1.0F) * 32767.0F)) & 0x7FFFU;
    return qx | (curved ? 0x8000U : 0U) | (qy << 16U);
}

auto diamond_molecules() -> std::array<std::uint32_t, 12> {
    return {
        pack_point16(0.50F, 0.02F, false),
        pack_point16(0.95F, 0.15F, true),
        pack_point16(0.98F, 0.50F, false),
        pack_point16(0.98F, 0.50F, false),
        pack_point16(0.85F, 0.95F, true),
        pack_point16(0.50F, 0.98F, false),
        pack_point16(0.50F, 0.98F, false),
        pack_point16(0.05F, 0.85F, true),
        pack_point16(0.02F, 0.50F, false),
        pack_point16(0.02F, 0.50F, false),
        pack_point16(0.15F, 0.05F, true),
        pack_point16(0.50F, 0.02F, false),
    };
}

auto scene_of(Extent extent, std::uint32_t count, rasm_vector_fill_rule rule, bool clipped, std::uint32_t frame) -> Scene_data {
    const auto base_curve = diamond_molecules();
    const rasm_vector_tile_uniforms uniforms{
        .background_color = simd_make_float4(0.06F, 0.07F, 0.09F, 1.0F),
        .viewport_width = extent.width,
        .viewport_height = extent.height,
        .tile_size = default_tile_size,
        .primitive_count = count,
    };
    const simd_uint2 tile_grid = rasm_vector_tile_grid(uniforms);
    Deterministic_lcg lcg{vector_seed ^ (frame * 0x9E37'79B9U) ^ count ^ extent.width};
    const auto primitives = std::views::indices(count) | std::views::transform([&](std::uint32_t idx) {
        const auto side_w = static_cast<float>(extent.width) * static_cast<float>(0.04 + 0.16 * lcg.next_unit());
        const auto side_h = static_cast<float>(extent.height) * static_cast<float>(0.04 + 0.16 * lcg.next_unit());
        const auto pos_x = static_cast<float>(lcg.next_unit()) * std::max(1.0F, static_cast<float>(extent.width) - side_w);
        const auto pos_y = static_cast<float>(lcg.next_unit()) * std::max(1.0F, static_cast<float>(extent.height) - side_h);
        const auto red = static_cast<float>(0.15 + 0.8 * lcg.next_unit());
        const auto green = static_cast<float>(0.15 + 0.8 * lcg.next_unit());
        const auto blue = static_cast<float>(0.15 + 0.8 * lcg.next_unit());
        const auto alpha = static_cast<float>(0.45 + 0.5 * lcg.next_unit());
        const std::uint16_t mode = idx % 7U == 0U ? static_cast<std::uint16_t>(blending_mode_code_multiply) : static_cast<std::uint16_t>(blending_mode_code_normal);
        return rasm_vector_primitive{
            .bounds = simd_make_float4(pos_x, pos_y, side_w, side_h),
            .fill_color = simd_make_float4(red, green, blue, alpha),
            .stroke_color = simd_make_float4(0.1F, 0.12F, 0.14F, 0.9F),
            .molecule_offset = 0U,
            .quad_count = 4U,
            .stroke_width = idx % 3U == 0U ? 2.5F : 0.0F,
            .fill_rule = rule,
            .blend_mode = mode,
        };
    }) | std::ranges::to<std::vector>();
    const auto ranges = primitives
                        | std::views::transform([uniforms](const rasm_vector_primitive& prim) { return rasm_vector_tiles_covered(prim.bounds, prim.stroke_width, uniforms); })
                        | std::ranges::to<std::vector>();
    const rasm_vector_clip clip_shape{
        .bounds =
            simd_make_float4(static_cast<float>(extent.width) * 0.1F, static_cast<float>(extent.height) * 0.1F, static_cast<float>(extent.width) * 0.8F, static_cast<float>(extent.height) * 0.8F),
        .molecule_offset = 0U,
        .quad_count = 4U,
        .fill_rule = rule,
        .opacity = 1.0F,
    };
    const auto clip_spans = std::views::indices(count)
                            | std::views::transform([clipped](std::uint32_t idx) { return rasm_vector_clip_span{.offset = 0U, .count = clipped && (idx % 4U == 0U) ? 1U : 0U}; })
                            | std::ranges::to<std::vector>();
    const std::uint32_t total_tile_hits = std::ranges::fold_left(ranges, 0U, [](std::uint32_t sum, const rasm_vector_tile_range& range) { return sum + (range.extent.x * range.extent.y); });
    return Scene_data{
        .uniforms = uniforms,
        .primitives = primitives,
        .ranges = ranges,
        .molecules = std::vector<std::uint32_t>{base_curve.begin(), base_curve.end()},
        .clip_spans = clip_spans,
        .clips = {clip_shape},
        .tiles_x = tile_grid.x,
        .tiles_y = tile_grid.y,
        .max_tile_indices = std::max(1U, total_tile_hits),
    };
}

template <typename... Values>
auto joined(std::expected<Values, Compute_error>... parts) -> std::expected<std::tuple<Values...>, Compute_error> {
    const std::array refused{(parts ? std::optional<Compute_error>{} : std::optional{parts.error()})...};
    const auto first = std::ranges::find_if(refused, [](const std::optional<Compute_error>& held) { return held.has_value(); });
    return first == refused.end() ? std::expected<std::tuple<Values...>, Compute_error>{std::tuple{*std::move(parts)...}} : std::unexpected{**first};
}

auto uploaded_bytes(const Compute_harness& harness, const auto& values) -> std::expected<id<MTLBuffer>, Compute_error> { return harness.buffer(std::as_bytes(std::span{values})); }

auto open_context(std::function<std::chrono::steady_clock::time_point()> now_fn) -> std::expected<std::shared_ptr<Bench_context>, std::string> {
    const std::filesystem::path metallib{RASM_VECTOR_METALLIB};
    return Compute_harness::open(metallib).transform_error(described).transform([&now_fn](Compute_harness harness) {
        auto inspector = Pipeline_inspector::open(harness);
        return std::make_shared<Bench_context>(Bench_context{.harness = std::move(harness), .inspector = std::move(inspector), .clock = std::move(now_fn)});
    });
}

// --- [WORKLOADS] -----------------------------------------------------------------------

[[gnu::aligned(128)]] auto vector_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context, Vector_row row) -> void {
    const Extent extent{.width = static_cast<std::uint32_t>(state.range(0)), .height = static_cast<std::uint32_t>(state.range(1))};
    const auto count = static_cast<std::uint32_t>(state.range(2));
    const Scene_data scene_a = scene_of(extent, count, row.rule, row.clipped, 0U);
    const Scene_data scene_b = scene_of(extent, count, row.rule, row.clipped, 1U);
    const std::uint32_t tile_count = scene_a.tiles_x * scene_a.tiles_y;
    const std::uint32_t indices_cap = std::max(scene_a.max_tile_indices, scene_b.max_tile_indices);
    const MTLTextureUsage out_usage = row.path == Vector_path::render ? (MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget) : (MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite);
    const auto measured = context.and_then([&](const std::shared_ptr<Bench_context>& ctx) {
        return joined(uploaded_bytes(ctx->harness, std::array{scene_a.uniforms}),
            uploaded_bytes(ctx->harness, scene_a.primitives),
            uploaded_bytes(ctx->harness, scene_b.primitives),
            uploaded_bytes(ctx->harness, scene_a.ranges),
            uploaded_bytes(ctx->harness, scene_b.ranges),
            uploaded_bytes(ctx->harness, scene_a.molecules),
            uploaded_bytes(ctx->harness, scene_a.clip_spans),
            uploaded_bytes(ctx->harness, scene_a.clips),
            ctx->harness.buffer(NSUInteger{tile_count * sizeof(rasm_vector_tile_bin)}),
            ctx->harness.buffer(NSUInteger{indices_cap * sizeof(std::uint32_t)}),
            ctx->harness.texture(MTLSizeMake(extent.width, extent.height, 1), MTLPixelFormatRGBA16Float, out_usage))
            .transform_error(described)
            .and_then([&](const auto& held) {
                const auto& [uni, prim_a, prim_b, ranges_a, ranges_b, mols, spans, clips, bins, indices, output] = held;
                const auto tiling_step = [&](id<MTLBuffer> ranges) -> Dispatch {
                    return Dispatch{
                        .entry = "vector_tile_bins",
                        .buffers = {{.index = 0, .buffer = uni}, {.index = 1, .buffer = ranges}, {.index = 2, .buffer = bins}, {.index = 3, .buffer = indices}},
                        .threadgroups = MTLSizeMake(scene_a.tiles_x, scene_a.tiles_y, 1U),
                        .pass_label = "tile_bins",
                    };
                };
                const auto tiling_frame = [&](id<MTLBuffer> ranges) -> std::vector<std::variant<Dispatch, test::metal::Fill, test::metal::Copy, Render_pass>> { return {tiling_step(ranges)}; };
                const auto compute_frame = [&](id<MTLBuffer> prims, id<MTLBuffer> ranges) -> std::vector<std::variant<Dispatch, test::metal::Fill, test::metal::Copy, Render_pass>> {
                    return {
                        tiling_step(ranges),
                        Dispatch{
                            .entry = "vector_resolve_compute",
                            .grid = MTLSizeMake(extent.width, extent.height, 1U),
                            .buffers =
                                {
                                    {.index = 0, .buffer = uni},
                                    {.index = 1, .buffer = prims},
                                    {.index = 2, .buffer = mols},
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
                const auto render_frame = [&](id<MTLBuffer> prims) -> std::vector<std::variant<Dispatch, test::metal::Fill, test::metal::Copy, Render_pass>> {
                    return {
                        Render_pass{
                            .label = "vector_render",
                            .colors = {Render_attachment{.texture = output, .clear = MTLClearColorMake(0.06, 0.07, 0.09, 1.0), .load = MTLLoadActionClear, .store = MTLStoreActionStore}},
                            .draws =
                                {
                                    Render_draw{
                                        .vertex_entry = "vector_quad_vertex",
                                        .fragment_entry = "vector_resolve_fragment",
                                        .vertex_buffers = {{.index = 0, .buffer = uni}, {.index = 1, .buffer = prims}},
                                        .fragment_buffers = {{.index = 1, .buffer = prims}, {.index = 2, .buffer = mols}, {.index = 5, .buffer = spans}, {.index = 6, .buffer = clips}},
                                        .write_masks = {MTLColorWriteMaskAll},
                                        .primitive = MTLPrimitiveTypeTriangleStrip,
                                        .vertex_count = 4U,
                                        .instance_count = count,
                                        .base_instance = 0U,
                                    },
                                },
                        },
                    };
                };
                const auto frames = [&] {
                    switch (row.path) {
                    case Vector_path::tiling:
                        return std::vector{tiling_frame(ranges_a), tiling_frame(ranges_b)};
                    case Vector_path::compute:
                        return std::vector{compute_frame(prim_a, ranges_a), compute_frame(prim_b, ranges_b)};
                    case Vector_path::render:
                        return std::vector{render_frame(prim_a), render_frame(prim_b)};
                    }
                }();
                const std::variant<id<MTLBuffer>, id<MTLTexture>> target =
                    row.path == Vector_path::tiling ? std::variant<id<MTLBuffer>, id<MTLTexture>>{bins} : std::variant<id<MTLBuffer>, id<MTLTexture>>{output};
                const std::size_t bytes = row.path == Vector_path::tiling
                                              ? (count * sizeof(rasm_vector_tile_range)) + (tile_count * sizeof(rasm_vector_tile_bin)) + (indices_cap * sizeof(std::uint32_t))
                                              : extent.pixels() * half_texel_bytes + (count * sizeof(rasm_vector_primitive));
                const Gpu_case_options options{
                    .inspector = std::ref(ctx->inspector),
                    .pixels = row.path == Vector_path::tiling ? std::size_t{tile_count} : extent.pixels(),
                    .bytes = bytes,
                    .complexity = extent.pixels() * count,
                    .mode = row.mode,
                    .include_counter_sample = row.mode != Commit_mode::unmeasured,
                };
                return Gpu_case::open(ctx->harness, frames, target, ctx->clock, options).transform([&](Gpu_case gpu) { gpu.measure(state); });
            });
    });
    verify_oracle(state, measured.has_value(), measured.error_or(""));
}

auto register_vector_benchmarks() -> void {
    const auto context = open_context(std::ref(std::chrono::steady_clock::now));
    std::ranges::for_each(vector_rows, [&](const Vector_row& row) {
        auto& registered = *benchmark::RegisterBenchmark(std::string{row.name}, vector_case, context, row);
        registered.ArgNames({"width", "height", "paths"})->UseManualTime()->Unit(benchmark::kNanosecond)->Complexity(benchmark::oAuto);
        const std::span<const std::array<std::int64_t, 2>> sizes =
            row.mode == Commit_mode::unmeasured ? std::span<const std::array<std::int64_t, 2>>{resolutions} : std::span<const std::array<std::int64_t, 2>>{full_hd_only};
        const std::span<const std::int64_t> counts = row.mode == Commit_mode::unmeasured ? std::span<const std::int64_t>{path_counts} : std::span<const std::int64_t>{timing_path_counts};
        std::ranges::for_each(sizes, [&](const std::array<std::int64_t, 2>& size) { std::ranges::for_each(counts, [&](std::int64_t paths) { registered.Args({size[0], size[1], paths}); }); });
    });
}

}

}

auto rasm::bench::register_benchmarks() -> void {
    record_gpu_context();
    vector_bench::register_vector_benchmarks();
}
