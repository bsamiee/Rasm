#import <Metal/Metal.h>
#include <benchmark/state.h>

#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <ranges>
#include <string>

#include "metal/compute.hpp"
#include "metal/runner.hpp"
#include "surfaces.hpp"

extern "C" {
#include "graphics/imaging/present/present.h"
}

namespace bench::imaging {

// --- [BENCHMARKS] ----------------------------------------------------------------------

namespace {

auto presentation(const test::metal::Compute_harness& harness, const benchmark::State& state, bool software) -> std::expected<Gpu_workload, test::metal::Compute_error> {
    const auto extent = extent_of(state);
    const auto storage = harness.device().supports32BitFloatFiltering ? Sample_storage::float32 : Sample_storage::float16;
    const Present_uniforms parameters{.opacity = 1.0F, .flipped = 0U, .software_linear = static_cast<std::uint32_t>(software), .sections = 0U, .half_plane = {}, .clip = {0.0F, 0.0F, 1.0F, 1.0F}, .color = {}};
    constexpr test::metal::Blending over{.rgb = {.destination = MTLBlendFactorOneMinusSourceAlpha}, .alpha = {.destination = MTLBlendFactorOneMinusSourceAlpha}};
    return lift(
        [&](id<MTLBuffer> uniforms, id<MTLTexture> target) {
            return sampled_workload(harness, extent, target, extent.pixels() * half_texel_bytes, {.alpha = metal_pixel_alpha_premultiplied, .storage = storage}, [&](id<MTLTexture> source) {
                return test::metal::Render_pass{
                    .label = "present",
                    .colors = {{.texture = target}},
                    .draws = {
                        {.vertex_entry = "present_vertex",
                            .fragment_entry = "present_fragment",
                            .vertex_buffers = {{.buffer = uniforms}},
                            .fragment_buffers = {{.buffer = uniforms}},
                            .fragment_textures = {{.texture = source}},
                            .targets = {{.blending = over}}}
                    }
                };
            });
        },
        harness.upload(std::views::single(parameters)),
        plane_of(harness, extent, MTLPixelFormatRGBA16Float, render_usage));
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_present(const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    register_workload(context, "imaging/present/hardware_linear", std::bind_back(presentation, false));
    register_workload(context, "imaging/present/software_linear", std::bind_back(presentation, true));
}

}
