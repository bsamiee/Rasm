#import <Metal/Metal.h>
#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cstdint>
#include <expected>
#include <memory>
#include <ranges>
#include <string>
#include <string_view>

#include "metal/compute.hpp"
#include "metal/runner.hpp"
#include "surfaces.hpp"

extern "C" {
#include "graphics/imaging/present/present.h"
}

namespace bench::imaging {

namespace {

using test::metal::Blending;
using test::metal::Compute_harness;
using test::metal::Render_draw;
using test::metal::Render_pass;

// --- [TYPES] ---------------------------------------------------------------------------

enum class Present_sampling : std::uint8_t { hardware_linear, software_linear };

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr Blending premultiplied_over{.rgb = {.destination = MTLBlendFactorOneMinusSourceAlpha}, .alpha = {.destination = MTLBlendFactorOneMinusSourceAlpha}};

// --- [MODELS] --------------------------------------------------------------------------

struct Present_row {
    std::string_view name;
    Present_sampling sampling;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto present_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context, Present_sampling sampling) -> void {
    const Extent extent = extent_of(state);
    const Present_uniforms parameters{.opacity = 1.0F, .flipped = 0U, .software_linear = sampling == Present_sampling::software_linear ? 1U : 0U, .half_plane = {}, .clip = {0.0F, 0.0F, 1.0F, 1.0F}};
    run_workload(state, context, [&](const Compute_harness& harness) {
        return lift(
            [&](id<MTLBuffer> uniforms, id<MTLTexture> target, id<MTLTexture> first, id<MTLTexture> second) {
                const auto frame = [&](id<MTLTexture> source) {
                    return Render_pass{
                        .label = "present",
                        .colors = {{.texture = target}},
                        .draws = {Render_draw{
                            .vertex_entry = "present_vertex",
                            .fragment_entry = "present_fragment",
                            .vertex_buffers = {{.index = 0, .buffer = uniforms}},
                            .fragment_buffers = {{.index = 0, .buffer = uniforms}},
                            .fragment_textures = {{.index = 0, .texture = source}},
                            .targets = {{.blending = premultiplied_over}}
                        }}
                    };
                };
                return Gpu_workload{
                    .frames = {{frame(first)}, {frame(second)}}, .output = target, .pixels = extent.pixels(), .bytes = extent.pixels() * (texel_bytes + half_texel_bytes), .complexity = extent.pixels()
                };
            },
            harness.upload(std::views::single(parameters)),
            plane_of(harness, extent, MTLPixelFormatRGBA16Float, render_usage),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U));
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_present(const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    constexpr std::array rows{
        Present_row{.name = "imaging/present/hardware_linear", .sampling = Present_sampling::hardware_linear},
        Present_row{.name = "imaging/present/software_linear", .sampling = Present_sampling::software_linear}
    };
    std::ranges::for_each(rows, [&](const Present_row& row) { sized(*benchmark::RegisterBenchmark(std::string{row.name}, present_case, context, row.sampling), resolutions); });
}

}
