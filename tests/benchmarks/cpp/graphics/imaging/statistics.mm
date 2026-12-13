#include <benchmark/state.h>

#include <cstdint>
#include <expected>
#include <vector>

#include "cases.hpp"

extern "C" {
#include "graphics/imaging/analysis/statistics.h"
}

namespace rasm::bench::imaging {

namespace {

using test::metal::Compute_harness;
using test::metal::Dispatch;
using test::metal::Fill;
using test::metal::Step;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr packed_float3 rec709_luminance{.x = 0.2126F, .y = 0.7152F, .z = 0.0722F};
constexpr std::uint32_t histogram_bins = 256U;
constexpr std::int32_t bins_per_stop = 32;
constexpr std::size_t histogram_planes = 4U;

}

// --- [OPERATIONS] ----------------------------------------------------------------------

template <Content Shape>
[[gnu::noinline, gnu::aligned(128)]] auto histogram(benchmark::State& state) -> void {
    const Extent extent = extent_of(state);
    run_case(state, [&](const Compute_harness& harness) {
        return joined(uploaded(harness, std::array{Histogram_parameters{.luminance = rec709_luminance, .bins_per_stop = bins_per_stop, .bins = histogram_bins}}),
            uploaded(harness, std::array{rasm_metal_grid_origin{}}),
            harness.buffer(NSUInteger{histogram_planes * histogram_bins * sizeof(std::uint32_t)}),
            image_of(harness, extent, 0U, Shape),
            image_of(harness, extent, 1U, Shape))
            .transform([&](const auto& held) {
                const auto& [parameters, origin, bins, first, second] = held;
                const auto frame = [&](id<MTLTexture> input) {
                    return std::vector<Step>{
                        Fill{.buffer = bins},
                        Dispatch{
                            .entry = "histogram_accumulate",
                            .grid = extent.size(),
                            .buffers = {{.index = 0, .buffer = parameters}, {.index = 1, .buffer = origin}, {.index = 2, .buffer = bins}},
                            .textures = {{.index = 0, .texture = input}},
                        },
                    };
                };
                return Workload{.frames = {frame(first), frame(second)}, .output = bins, .bytes = extent.pixels() * texel_bytes, .complexity = extent.pixels()};
            });
    });
}

[[gnu::noinline, gnu::aligned(128)]] auto luminance_samples(benchmark::State& state) -> void {
    const Extent extent = extent_of(state);
    run_case(state, [&](const Compute_harness& harness) {
        const Luminance_samples parameters{
            .weights = rec709_luminance,
            .region = {.left = 0, .top = 0, .right = static_cast<std::int32_t>(extent.width), .bottom = static_cast<std::int32_t>(extent.height)},
            .floor = 1.0e-4F,
            .uncovered = 0.0F,
            .greatest = 0U,
            .logarithmic = 1U,
            .stored = 0U,
        };
        return joined(uploaded(harness, std::array{parameters}),
            plane_of(harness, extent, MTLPixelFormatR32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U))
            .transform([&](const auto& held) {
                const auto& [settings, output, first, second] = held;
                const auto frame = [&](id<MTLTexture> input) {
                    return std::vector<Step>{Dispatch{
                        .entry = "luminance_samples",
                        .grid = extent.size(),
                        .buffers = {{.index = 0, .buffer = settings}},
                        .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = input}},
                    }};
                };
                return Workload{.frames = {frame(first), frame(second)}, .output = output, .bytes = extent.pixels() * (texel_bytes + sizeof(float)), .complexity = extent.pixels()};
            });
    });
}

template auto histogram<Content::natural>(benchmark::State& state) -> void;
template auto histogram<Content::flat>(benchmark::State& state) -> void;

}
