#include <benchmark/benchmark_api.h>
#include <benchmark/counter.h>
#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cstdint>
#include <expected>
#include <format>
#include <ranges>
#include <string>
#include <string_view>
#include <variant>
#include <vector>

#include "bench/deterministic_lcg.hpp"
#include "bench/runner.hpp"
#include "cases.hpp"

extern "C" {
#include "graphics/imaging/optics/bloom.h"
#include "graphics/imaging/present/present.h"
}

namespace rasm::bench::imaging {

namespace {

using test::metal::Commit_mode;
using test::metal::Compile_metrics;
using test::metal::Compute_error;
using test::metal::Compute_harness;
using test::metal::Copy;
using test::metal::Dispatch;
using test::metal::Render_draw;
using test::metal::Render_pass;
using test::metal::Stitched_graph;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::size_t mebibyte = std::size_t{1U} << 20U;
constexpr std::array downsamples{Bloom_downsample{.weighted = 1U}, Bloom_downsample{.weighted = 0U}};

// --- [MODELS] --------------------------------------------------------------------------

struct Compile_target {
    std::string_view name;
    std::string_view entry;
    bool stitched;
};

constexpr std::array<Compile_target, 3> compile_targets{
    Compile_target{.name = "imaging/compile/convolution", .entry = "convolution_tiled", .stitched = false},
    Compile_target{.name = "imaging/compile/kuwahara_sectors", .entry = "kuwahara_sectors", .stitched = false},
    Compile_target{.name = "imaging/compile/color_grade_stitched", .entry = "color_program", .stitched = true},
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto words_of(const Compute_harness& harness, std::size_t bytes, std::uint32_t frame) -> std::expected<id<MTLBuffer>, Compute_error> {
    return harness.buffer(NSUInteger{bytes}).transform([frame](id<MTLBuffer> _Nonnull buffer) {
        Deterministic_lcg lcg{imaging_seed ^ (frame * 0x9E37'79B9U)};
        std::ranges::generate(test::metal::buffer_span<std::uint64_t>(buffer), [&lcg] { return lcg.next_u64(); });
        return buffer;
    });
}

auto extents_of(Extent extent, std::size_t levels) -> std::vector<Extent> {
    return std::views::iota(0UZ, levels)
           | std::views::transform([extent](std::size_t level) { return std::ranges::fold_left(std::views::iota(0UZ, level + 1U), extent, [](Extent held, std::size_t) { return held.halved(); }); })
           | std::ranges::to<std::vector>();
}

// --- [WORKLOADS] -----------------------------------------------------------------------

[[gnu::aligned(128)]] auto copy_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const auto bytes = static_cast<std::size_t>(state.range(0)) * mebibyte;
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(harness.buffer(NSUInteger{bytes}), words_of(harness, bytes, 0U), words_of(harness, bytes, 1U)).transform([&](const auto& held) {
            const auto& [destination, first, second] = held;
            return Workload{
                .frames = {{Copy{.source = first, .destination = destination}}, {Copy{.source = second, .destination = destination}}},
                .output = destination,
                .bytes = bytes * 2U,
                .complexity = bytes,
            };
        });
    });
}

[[gnu::aligned(128)]] auto heap_or_timed_bloom_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context, bool use_heap, Commit_mode mode) -> void {
    const Extent extent = extent_of(state);
    const std::size_t levels = 4U;
    const auto extents = extents_of(extent, levels);
    const auto merges = std::views::indices(levels) | std::views::transform([](std::size_t at) {
        const auto scale = static_cast<float>(levels + 1U - at);
        return Bloom_merge{.fine = 1.0F / scale, .coarse = (scale - 1.0F) / scale};
    }) | std::ranges::to<std::vector>();
    run_workload(state, context, [&](const Compute_harness& harness) -> std::expected<Workload, Compute_error> {
        const NSUInteger heap_bytes = std::ranges::fold_left(extents, NSUInteger{0U}, [](NSUInteger sum, Extent size) { return sum + (size.pixels() * half_texel_bytes * 4U); }) + (4U * mebibyte);
        const auto backing = use_heap ? harness.heap(heap_bytes).transform([](id<MTLHeap> _Nonnull made) -> id<MTLHeap> { return made; }) : std::expected<id<MTLHeap>, Compute_error>{nil};
        return backing.and_then([&](id<MTLHeap> heap_handle) {
            const auto alloc_plane = [&](Extent size) {
                return heap_handle != nil ? test::metal::heap_texture(static_cast<id<MTLHeap> _Nonnull>(heap_handle), size.size(), MTLPixelFormatRGBA16Float, sampled_usage)
                                          : plane_of(harness, size, MTLPixelFormatRGBA16Float);
            };
            const auto planes = [&](std::span<const Extent> sizes) { return test::metal::collected(sizes | std::views::transform(alloc_plane)); };
            return joined(uploaded(harness, downsamples),
                uploaded(harness, merges),
                planes(extents),
                planes(std::span{extents}.first(levels - 1U)),
                plane_of(harness, extent, MTLPixelFormatRGBA32Float),
                image_of(harness, extent, 0U),
                image_of(harness, extent, 1U))
                .transform([&](const auto& held) {
                    const auto& [downsampled, merged, pyramid, blends, target, first, second] = held;
                    const auto size = [&](std::size_t at) { return at == 0U ? extent : extents[at - 1U]; };
                    const auto frame = [&](id<MTLTexture> source) {
                        const auto finer = [&](std::size_t at) { return at == 0U ? source : pyramid[at - 1U]; };
                        const auto blended = [&](std::size_t at) { return at == 0U ? target : at == levels ? pyramid[levels - 1U] : blends[at - 1U]; };
                        return std::views::indices(2U * levels) | std::views::transform([&](std::size_t pass) -> std::variant<Dispatch, test::metal::Fill, Copy, Render_pass> {
                            const auto at = pass < levels ? pass : 2U * levels - 1U - pass;
                            return pass < levels ? Dispatch{.entry = "bloom_downsample",
                                                                .grid = extents[at].size(),
                                                                .buffers = {{.index = 0, .buffer = downsampled, .offset = (at == 0U ? 0U : 1U) * sizeof(Bloom_downsample)}},
                                                                .textures = {{.index = 0, .texture = pyramid[at]}, {.index = 1, .texture = finer(at)}},
                                                                .pass_label = "bloom_downsample",
                                                            }
                                                          : Dispatch{.entry = "bloom_merge",
                                                                .grid = size(at).size(),
                                                                .buffers = {{.index = 0, .buffer = merged, .offset = at * sizeof(Bloom_merge)}},
                                                                .textures = {{.index = 0, .texture = blended(at)}, {.index = 1, .texture = finer(at)}, {.index = 2, .texture = blended(at + 1U)}},
                                                                .pass_label = "bloom_merge",
                                                            };
                        }) | std::ranges::to<std::vector>();
                    };
                    const auto texel = [](std::size_t at) { return at == 0U ? texel_bytes : half_texel_bytes; };
                    return Workload{
                        .frames = {frame(first), frame(second)},
                        .output = target,
                        .heap = heap_handle,
                        .pixels = extent.pixels(),
                        .bytes = std::ranges::fold_left(std::views::indices(levels),
                            0UZ,
                            [&](std::size_t sum, std::size_t at) { return sum + (size(at).pixels() * texel(at) * 3U) + (extents[at].pixels() * half_texel_bytes * 2U); }),
                        .complexity = extent.pixels(),
                        .mode = mode,
                    };
                });
        });
    });
}

[[gnu::aligned(128)]] auto stage_or_counter_convolution_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context, Commit_mode mode, bool sample_buffer)
    -> void {
    const Extent extent = extent_of(state);
    constexpr std::array<float, 25> taps{
        1.0F / 256.0F,
        4.0F / 256.0F,
        6.0F / 256.0F,
        4.0F / 256.0F,
        1.0F / 256.0F,
        4.0F / 256.0F,
        16.0F / 256.0F,
        24.0F / 256.0F,
        16.0F / 256.0F,
        4.0F / 256.0F,
        6.0F / 256.0F,
        24.0F / 256.0F,
        36.0F / 256.0F,
        24.0F / 256.0F,
        6.0F / 256.0F,
        4.0F / 256.0F,
        16.0F / 256.0F,
        24.0F / 256.0F,
        16.0F / 256.0F,
        4.0F / 256.0F,
        1.0F / 256.0F,
        4.0F / 256.0F,
        6.0F / 256.0F,
        4.0F / 256.0F,
        1.0F / 256.0F,
    };
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(uploaded_value(harness, centered(5U)),
            uploaded_value(harness, rasm_metal_grid_origin{}),
            uploaded(harness, taps),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U))
            .transform([&](const auto& held) {
                const auto& [window, origin, weights, output, first, second] = held;
                const auto frame = [&](id<MTLTexture> input) {
                    return Dispatch{
                        .entry = "convolution_tiled",
                        .grid = extent.size(),
                        .buffers = {{.index = 0, .buffer = window}, {.index = 1, .buffer = origin}, {.index = 2, .buffer = weights}},
                        .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = input}},
                        .threadgroup = tile_group,
                        .pass_label = "convolution_5x5",
                    };
                };
                return Workload{
                    .frames = {{frame(first)}, {frame(second)}},
                    .output = output,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * texel_bytes * 2U,
                    .complexity = extent.pixels(),
                    .mode = mode,
                    .include_counter_sample = sample_buffer,
                };
            });
    });
}

[[gnu::aligned(128)]] auto stage_present_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(uploaded_value(harness, Present_uniforms{.opacity = 1.0F, .flipped = 0U, .software_linear = 0U}),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float, render_usage),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U))
            .transform([&](const auto& held) {
                const auto& [settings, target, first, second] = held;
                const auto frame = [&](id<MTLTexture> source) {
                    return Render_pass{
                        .label = "present",
                        .colors = {{.texture = target, .load = MTLLoadActionClear, .store = MTLStoreActionStore}},
                        .draws =
                            {
                                Render_draw{
                                    .vertex_entry = "present_vertex",
                                    .fragment_entry = "present_fragment",
                                    .vertex_buffers = {{.index = 0, .buffer = settings}},
                                    .fragment_buffers = {{.index = 0, .buffer = settings}},
                                    .fragment_textures = {{.index = 0, .texture = source}},
                                    .primitive = MTLPrimitiveTypeTriangle,
                                    .vertex_count = 3U,
                                    .instance_count = 1U,
                                },
                            },
                    };
                };
                return Workload{
                    .frames = {{frame(first)}, {frame(second)}},
                    .output = target,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * texel_bytes * 2U,
                    .complexity = extent.pixels(),
                    .mode = Commit_mode::stage_timestamps_precise,
                    .include_counter_sample = true,
                };
            });
    });
}

[[gnu::aligned(128)]] auto compile_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context, Compile_target target) -> void {
    const auto measured = context.and_then([&](const std::shared_ptr<Bench_context>& ctx) -> std::expected<void, std::string> {
        const Dispatch spec{
            .entry = std::string{target.entry},
            .grid = MTLSizeMake(1, 1, 1),
            .stitched = target.stitched
                            ? std::optional{Stitched_graph{.function_name = "color_run", .steps = {"unpremultiply", "primary", "gamut_compression", "aces_fitted", "transfer_gamma", "premultiply"}}}
                            : std::nullopt,
        };
        double cold_sum = 0.0;
        double archive_sum = 0.0;
        double bin_archive_sum = 0.0;
        double cached_sum = 0.0;
        std::uint64_t iterations = 0ULL;
        Compile_metrics latest{};
        std::optional<std::string> failure{};
        const auto completed = measure(state, [&] {
            const auto reading = ctx->inspector.measure_compile(spec, ctx->clock, static_cast<std::uint32_t>(iterations + 1ULL));
            std::ranges::for_each(reading ? std::optional{*reading} : std::nullopt, [&](const Compile_metrics& metrics) {
                cold_sum += metrics.cold_ns;
                archive_sum += metrics.archive_ns;
                bin_archive_sum += metrics.binary_archive_ns;
                cached_sum += metrics.cached_ns;
                latest = metrics;
                iterations += 1ULL;
            });
            std::ranges::for_each(!reading ? std::optional{reading.error().detail} : std::nullopt, [&](const std::string& detail) {
                failure = detail;
                state.SkipWithError(detail);
            });
            return reading.has_value();
        });
        const double count = static_cast<double>(std::max<std::uint64_t>(1ULL, iterations));
        std::ranges::for_each(completed && !failure ? std::optional{latest} : std::nullopt, [&](const Compile_metrics& metrics) {
            state.counters["compile_cold_ns"] = benchmark::Counter{cold_sum / count};
            state.counters["compile_archive_ns"] = benchmark::Counter{archive_sum / count};
            state.counters["compile_binary_archive_ns"] = benchmark::Counter{bin_archive_sum / count};
            state.counters["compile_cached_ns"] = benchmark::Counter{cached_sum / count};
            state.counters["pipeline_archive_bytes"] = benchmark::Counter{static_cast<double>(metrics.archive_bytes)};
            state.counters["pipeline_binary_archive_bytes"] = benchmark::Counter{static_cast<double>(metrics.binary_archive_bytes)};
            state.counters["pipeline_binary_bytes"] = benchmark::Counter{static_cast<double>(metrics.binary_bytes)};
            state.counters["pipeline_code_bytes"] = benchmark::Counter{static_cast<double>(metrics.code_bytes)};
        });
        return failure ? std::expected<void, std::string>{std::unexpect, *failure} : std::expected<void, std::string>{};
    });
    verify_oracle(state, measured.has_value(), measured.error_or(""));
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_pipeline(const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    benchmark::RegisterBenchmark("imaging/copy", copy_case, context)->ArgName("mebibytes")->Arg(16)->Arg(256)->UseManualTime()->Unit(benchmark::kMicrosecond)->Complexity(benchmark::oN);
    sized(*benchmark::RegisterBenchmark("imaging/heap/bloom", heap_or_timed_bloom_case, context, true, Commit_mode::unmeasured), std::span{resolutions}.first<2U>());
    sized(*benchmark::RegisterBenchmark("imaging/pass_timing/bloom", heap_or_timed_bloom_case, context, false, Commit_mode::pass_timestamps), std::span{resolutions}.first<2U>());
    sized(*benchmark::RegisterBenchmark("imaging/stage_timing/convolution", stage_or_counter_convolution_case, context, Commit_mode::stage_timestamps_precise, false),
        std::span{resolutions}.first<2U>());
    sized(*benchmark::RegisterBenchmark("imaging/stage_timing/present", stage_present_case, context), std::span{resolutions}.first<2U>());
    sized(*benchmark::RegisterBenchmark("imaging/counter_sample/convolution", stage_or_counter_convolution_case, context, Commit_mode::unmeasured, true), std::span{resolutions}.first<2U>());
    std::ranges::for_each(
        compile_targets, [&](const Compile_target& target) { benchmark::RegisterBenchmark(std::string{target.name}, compile_case, context, target)->UseRealTime()->Unit(benchmark::kMicrosecond); });
}

}
