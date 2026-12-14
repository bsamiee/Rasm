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

#include "bench/deterministic_lcg.hpp"
#include "bench/runner.hpp"
#include "cases.hpp"

namespace rasm::bench::imaging {

namespace {

using test::metal::Commit_mode;
using test::metal::Compile_metrics;
using test::metal::Compute_error;
using test::metal::Compute_harness;
using test::metal::Copy;
using test::metal::Dispatch;
using test::metal::Stitched_graph;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::size_t mebibyte = std::size_t{1U} << 20U;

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
        const auto completed = measure(state, [&] {
            return ctx->inspector.measure_compile(spec, ctx->clock, static_cast<std::uint32_t>(iterations + 1ULL))
                .transform([&](const Compile_metrics& metrics) {
                    cold_sum += metrics.cold_ns;
                    archive_sum += metrics.archive_ns;
                    bin_archive_sum += metrics.binary_archive_ns;
                    cached_sum += metrics.cached_ns;
                    ++iterations;
                    return metrics;
                })
                .transform_error([&state](const Compute_error& failure) {
                    state.SkipWithError(failure.detail);
                    return failure.detail;
                });
        });
        return completed.transform([&](const Compile_metrics& metrics) {
            const double count = static_cast<double>(std::max<std::uint64_t>(1ULL, iterations));
            state.counters["compile_cold_ns"] = benchmark::Counter{cold_sum / count};
            state.counters["compile_archive_ns"] = benchmark::Counter{archive_sum / count};
            state.counters["compile_binary_archive_ns"] = benchmark::Counter{bin_archive_sum / count};
            state.counters["compile_cached_ns"] = benchmark::Counter{cached_sum / count};
            state.counters["pipeline_archive_bytes"] = benchmark::Counter{static_cast<double>(metrics.archive_bytes)};
            state.counters["pipeline_binary_archive_bytes"] = benchmark::Counter{static_cast<double>(metrics.binary_archive_bytes)};
            state.counters["pipeline_binary_bytes"] = benchmark::Counter{static_cast<double>(metrics.binary_bytes)};
            state.counters["pipeline_code_bytes"] = benchmark::Counter{static_cast<double>(metrics.code_bytes)};
        });
    });
    verify_oracle(state, measured.has_value(), measured.error_or(""));
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_pipeline(const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    benchmark::RegisterBenchmark("imaging/copy", copy_case, context)->ArgName("mebibytes")->Arg(16)->Arg(256)->UseManualTime()->Unit(benchmark::kMicrosecond)->Complexity(benchmark::oN);
    sized(*benchmark::RegisterBenchmark("imaging/stage_timing/convolution", stage_or_counter_convolution_case, context, Commit_mode::stage_timestamps_precise, false),
        std::span{resolutions}.first<2U>());
    sized(*benchmark::RegisterBenchmark("imaging/counter_sample/convolution", stage_or_counter_convolution_case, context, Commit_mode::unmeasured, true), std::span{resolutions}.first<2U>());
    std::ranges::for_each(
        compile_targets, [&](const Compile_target& target) { benchmark::RegisterBenchmark(std::string{target.name}, compile_case, context, target)->UseRealTime()->Unit(benchmark::kMicrosecond); });
}

}
