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
#include <limits>
#include <memory>
#include <ranges>
#include <span>
#include <string>
#include <utility>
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
using test::metal::Render_pass;
using test::metal::Step;

// --- [TYPES] ---------------------------------------------------------------------------

enum class Vector_path : std::uint8_t { compute, render };

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::uint32_t vector_seed = 0x5EC7'2026U;
constexpr std::uint32_t clip_every = 4U;

constexpr std::array<Extent, 3> resolutions{Extent{.width = 512U, .height = 512U}, Extent{.width = 1920U, .height = 1080U}, Extent{.width = 3840U, .height = 2160U}};
constexpr std::array<std::int64_t, 3> path_counts{64, 256, 1024};
constexpr std::array<std::int64_t, 3> tile_sizes{8, 16, 32};
constexpr auto timing_resolutions = std::span{resolutions}.subspan<resolutions.size() / 2, 1>();
constexpr auto timing_path_counts = std::span{path_counts}.subspan<path_counts.size() / 2, 1>();
constexpr auto fixed_tile_sizes = std::span{tile_sizes}.subspan<tile_sizes.size() / 2, 1>();
constexpr simd_float4 background = {0.06F, 0.07F, 0.09F, 1.0F};

// --- [MODELS] --------------------------------------------------------------------------

struct Raster_target {
    vector_tile_uniforms scene;
    id<MTLBuffer> uniforms;
    id<MTLBuffer> points;
    id<MTLBuffer> spans;
    id<MTLBuffer> clips;
    id<MTLTexture> output;

    auto paint_bindings(id<MTLBuffer> primitives) const -> std::array<test::metal::Buffer_binding, 4> {
        return {{{.index = 1, .buffer = primitives}, {.index = 2, .buffer = points}, {.index = 5, .buffer = spans}, {.index = 6, .buffer = clips}}};
    }

    auto draw(id<MTLBuffer> primitives) const -> std::vector<Step> {
        const auto color = scene.background_color;
        const auto rgb = color.xyz * color.w;
        return {Render_pass{
            .label = "vector_render",
            .colors = {{.texture = output, .clear = MTLClearColorMake(double(rgb.x), double(rgb.y), double(rgb.z), double(color.w))}},
            .draws = {
                {.vertex_entry = "vector_quad_vertex",
                    .fragment_entry = "vector_resolve_fragment",
                    .vertex_buffers = {{.index = 0, .buffer = uniforms}, {.index = 1, .buffer = primitives}},
                    .fragment_buffers = paint_bindings(primitives) | std::ranges::to<std::vector>(),
                    .primitive = MTLPrimitiveTypeTriangleStrip,
                    .vertex_count = 4U,
                    .instance_count = scene.primitive_count}
            }
        }};
    }

    auto resolve(MTLSize grid, id<MTLBuffer> primitives, id<MTLBuffer> ranges, id<MTLBuffer> bins, id<MTLBuffer> indices) const -> std::vector<Step> {
        const std::array tiling{
            test::metal::Buffer_binding{.index = 0, .buffer = uniforms}, test::metal::Buffer_binding{.index = 3, .buffer = bins}, test::metal::Buffer_binding{.index = 4, .buffer = indices}
        };
        return {
            Dispatch{
                .entry = "vector_tile_bins",
                .grid = grid,
                .buffers = {{.index = 0, .buffer = uniforms}, {.index = 1, .buffer = ranges}, {.index = 2, .buffer = bins}, {.index = 3, .buffer = indices}},
                .simd_rows = true,
                .pass_label = "tile_bins"
            },
            Dispatch{
                .entry = "vector_resolve_compute",
                .grid = MTLSizeMake(scene.viewport_width, scene.viewport_height, 1U),
                .buffers = std::views::concat(paint_bindings(primitives), tiling) | std::ranges::to<std::vector>(),
                .textures = {{.index = 0, .texture = output}},
                .pass_label = "resolve"
            }
        };
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto packed_point(std::uint32_t across_percent, std::uint32_t down_percent, bool curved) noexcept -> std::uint32_t {
    const auto quantized = [](std::uint32_t percent) static { return (std::min(percent, 100U) * std::uint32_t{std::numeric_limits<std::int16_t>::max()} + 50U) / 100U; };
    constexpr std::uint32_t lane = std::numeric_limits<std::uint16_t>::digits;
    constexpr std::uint32_t control = 1U << std::uint32_t{std::numeric_limits<std::int16_t>::digits};
    return quantized(across_percent) | (curved ? control : 0U) | (quantized(down_percent) << lane);
}

constexpr auto diamond = [] static {
    const auto top = packed_point(50U, 2U, false);
    const auto right = packed_point(98U, 50U, false);
    const auto bottom = packed_point(50U, 98U, false);
    const auto left = packed_point(2U, 50U, false);
    return std::array{
        std::array{top, packed_point(95U, 15U, true), right},
        std::array{right, packed_point(85U, 95U, true), bottom},
        std::array{bottom, packed_point(5U, 85U, true), left},
        std::array{left, packed_point(15U, 5U, true), top}
    };
}();

auto make_primitives(const vector_tile_uniforms& uniforms, std::uint32_t frame) -> std::vector<vector_primitive> {
    const auto width = static_cast<float>(uniforms.viewport_width);
    const auto height = static_cast<float>(uniforms.viewport_height);
    Deterministic_lcg lcg{vector_seed ^ (frame * 0x9E37'79B9U) ^ uniforms.primitive_count ^ uniforms.viewport_width};
    const auto unit = [&lcg](double low, double span) { return static_cast<float>(low + (span * lcg.next_unit())); };
    std::vector<vector_primitive> primitives;
    primitives.reserve(uniforms.primitive_count);
    std::ranges::for_each(std::views::indices(uniforms.primitive_count), [&](std::uint32_t at) {
        const float side_w = width * unit(0.04, 0.16);
        const float side_h = height * unit(0.04, 0.16);
        const float left = unit(0.0, 1.0) * std::max(1.0F, width - side_w);
        const float top = unit(0.0, 1.0) * std::max(1.0F, height - side_h);
        const simd_float4 color{unit(0.15, 0.8), unit(0.15, 0.8), unit(0.15, 0.8), unit(0.45, 0.5)};
        primitives.push_back(
            {.bounds = simd_make_float4(left, top, side_w, side_h),
                .fill_color = color,
                .stroke_color = simd_make_float4(0.1F, 0.12F, 0.14F, 0.9F),
                .point_offset = 0U,
                .quad_count = static_cast<std::uint32_t>(diamond.size()),
                .stroke_width = at % 3U == 0U ? 2.5F : 0.0F,
                .fill_rule = at % 2U == 0U ? vector_fill_rule_non_zero : vector_fill_rule_even_odd,
                .blend_mode = static_cast<std::uint16_t>(at % 7U == 0U ? blending_mode_code_multiply : blending_mode_code_normal),
                .fill_image = {},
                .stroke_image = {}});
    });
    return primitives;
}

[[gnu::aligned(128)]] auto rasterize(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context, Vector_path path, Commit_mode mode) -> void {
    @autoreleasepool {
        const Extent extent = extent_of(state);
        const auto count = static_cast<std::uint32_t>(state.range(2));
        const vector_tile_uniforms settings{
            .background_color = background, .viewport_width = extent.width, .viewport_height = extent.height, .tile_size = static_cast<std::uint32_t>(state.range(3)), .primitive_count = count
        };
        run_workload(state, context, [&](const Compute_harness& harness) {
            const std::array scenes{make_primitives(settings, 0U), make_primitives(settings, 1U)};
            const simd_float2 size{static_cast<float>(extent.width), static_cast<float>(extent.height)};
            const vector_clip clip{
                .bounds = simd_make_float4(size * 0.1F, size * 0.8F),
                .point_offset = 0U,
                .quad_count = static_cast<std::uint32_t>(diamond.size()),
                .opacity = 1.0F,
                .fill_rule = vector_fill_rule_non_zero
            };
            const auto clip_spans = std::views::indices(count)
                                    | std::views::transform([](std::uint32_t at) static { return vector_clip_span{.offset = 0U, .count = at % clip_every == 0U ? 1U : 0U}; })
                                    | std::ranges::to<std::vector>();
            const MTLTextureUsage usage = MTLTextureUsageShaderRead | (path == Vector_path::render ? MTLTextureUsageRenderTarget : MTLTextureUsageShaderWrite);
            const auto build = [&](id<MTLBuffer> uniforms, id<MTLBuffer> points, id<MTLBuffer> spans, id<MTLBuffer> clips, id<MTLTexture> output) {
                const Raster_target target{.scene = settings, .uniforms = uniforms, .points = points, .spans = spans, .clips = clips, .output = output};
                const auto assemble = [&](auto frames, std::size_t tiling_bytes) {
                    return test::metal::collected(std::move(frames)).transform([&](std::vector<std::vector<Step>> commands) {
                        return Gpu_workload{
                            .frames = std::move(commands),
                            .output = output,
                            .pixels = extent.pixels(),
                            .bytes = extent.pixels() * sizeof(std::array<_Float16, 4>) + count * sizeof(vector_primitive) + tiling_bytes,
                            .complexity = extent.pixels() * count,
                            .mode = mode
                        };
                    });
                };
                const auto render = [&] {
                    return assemble(scenes | std::views::transform([&](const auto& scene) { return harness.upload(scene).transform(std::bind_front<&Raster_target::draw>(std::cref(target))); }), 0U);
                };
                const auto compute = [&] {
                    const auto grid = vector_tile_grid(settings);
                    const auto ranges = scenes | std::views::transform([&](const auto& scene) {
                        return scene
                               | std::views::transform([&](const vector_primitive& primitive) { return vector_tiles_covered(primitive.bounds, primitive.stroke_width, settings); })
                               | std::ranges::to<std::vector>();
                    }) | std::ranges::to<std::vector>();
                    const auto references = [](const auto& coverage) static {
                        return std::ranges::fold_left(coverage, 0UZ, [](std::size_t sum, vector_tile_range range) static { return sum + std::size_t{range.extent.x} * range.extent.y; });
                    };
                    const auto bin_bytes = std::size_t{grid.x} * grid.y * sizeof(vector_tile_bin);
                    const auto index_bytes = std::max(1UZ, std::ranges::max(ranges | std::views::transform(references))) * sizeof(std::uint32_t);
                    const auto record = [&](id<MTLBuffer> bins, id<MTLBuffer> indices) {
                        const auto frame = [&](const auto& scene, const auto& coverage) {
                            return lift([&](id<MTLBuffer> primitives, id<MTLBuffer> tiles) { return target.resolve(MTLSizeMake(grid.x, grid.y, 1U), primitives, tiles, bins, indices); },
                                harness.upload(scene),
                                harness.upload(coverage));
                        };
                        return assemble(std::views::zip_transform(frame, scenes, ranges), count * sizeof(vector_tile_range) + 2U * (bin_bytes + index_bytes));
                    };
                    return lift(record, harness.buffer(bin_bytes), harness.buffer(index_bytes));
                };
                return path == Vector_path::compute ? compute() : render();
            };
            return lift(build,
                harness.upload(std::array{settings}),
                harness.upload(diamond),
                harness.upload(clip_spans),
                harness.upload(std::array{clip}),
                harness.texture(extent.size(), MTLPixelFormatRGBA16Float, usage));
        });
    }
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_benchmarks() -> void {
    @autoreleasepool {
        record_gpu_context();
        const auto context = open_context(VECTOR_METALLIB, std::ref(std::chrono::steady_clock::now));
        const auto register_case =
            [&](const std::string& name, Vector_path path, Commit_mode mode, std::span<const Extent> sizes, std::span<const std::int64_t> paths, std::span<const std::int64_t> tiles) {
                sized(*benchmark::RegisterBenchmark(name, rasterize, context, path, mode), sizes, Parameter{.name = "paths", .values = paths}, Parameter{.name = "tile_size", .values = tiles});
            };
        register_case("vector/compute", Vector_path::compute, Commit_mode::unmeasured, resolutions, path_counts, tile_sizes);
        register_case("vector/render", Vector_path::render, Commit_mode::unmeasured, resolutions, path_counts, fixed_tile_sizes);
        register_case("vector/pass_timing/compute", Vector_path::compute, Commit_mode::pass_timestamps, timing_resolutions, timing_path_counts, fixed_tile_sizes);
        register_case("vector/stage_timing/render", Vector_path::render, Commit_mode::stage_timestamps_precise, timing_resolutions, timing_path_counts, fixed_tile_sizes);
    }
}

}
