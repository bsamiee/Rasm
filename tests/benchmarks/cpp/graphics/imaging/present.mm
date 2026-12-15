#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cstdint>
#include <expected>
#include <format>
#include <memory>
#include <string>
#include <string_view>

#include "cases.hpp"

extern "C" {
#include "graphics/imaging/present/guides.h"
#include "graphics/imaging/present/present.h"
}

namespace rasm::bench::imaging {

namespace {

using test::metal::Compute_harness;
using test::metal::Dispatch;
using test::metal::Render_draw;
using test::metal::Render_pass;

// --- [MODELS] --------------------------------------------------------------------------

struct Present_mode {
    std::string_view name;
    std::uint32_t software_linear;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::array present_modes{
    Present_mode{.name = "hardware_linear", .software_linear = 0U},
    Present_mode{.name = "software_linear", .software_linear = 1U},
};

// --- [WORKLOADS] -----------------------------------------------------------------------

[[gnu::aligned(128)]] auto depth_meters_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(uploaded_value(harness, Depth_meters{.meters = 2.5F}),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            r32_plane_of(harness, extent, 0U, 20.0F),
            r32_plane_of(harness, extent, 1U, 20.0F))
            .transform([&](const auto& held) {
                const auto& [record, output, first, second] = held;
                const auto frame = [&](id<MTLTexture> distances) {
                    return Dispatch{
                        .entry = "depth_meters",
                        .grid = extent.size(),
                        .buffers = {{.index = 0, .buffer = record}},
                        .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = distances}},
                    };
                };
                return Gpu_workload{
                    .frames = {{frame(first)}, {frame(second)}},
                    .output = output,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * (sizeof(float) + texel_bytes),
                    .complexity = extent.pixels(),
                };
            });
    });
}

[[gnu::aligned(128)]] auto present_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context, const Present_mode& mode) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(uploaded_value(harness, Present_uniforms{.opacity = 1.0F, .flipped = 0U, .software_linear = mode.software_linear}),
            plane_of(harness, extent, MTLPixelFormatRGBA16Float, render_usage),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U))
            .transform([&](const auto& held) {
                const auto& [uniforms, target, first, second] = held;
                const auto frame = [&](id<MTLTexture> source) {
                    return Render_pass{
                        .label = "present",
                        .colors = {{.texture = target}},
                        .draws =
                            {
                                Render_draw{
                                    .vertex_entry = "present_vertex",
                                    .fragment_entry = "present_fragment",
                                    .vertex_buffers = {{.index = 0, .buffer = uniforms}},
                                    .fragment_buffers = {{.index = 0, .buffer = uniforms}},
                                    .fragment_textures = {{.index = 0, .texture = source}},
                                },
                            },
                    };
                };
                return Gpu_workload{
                    .frames = {{frame(first)}, {frame(second)}},
                    .output = target,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * (texel_bytes + half_texel_bytes),
                    .complexity = extent.pixels(),
                };
            });
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_present(const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    sized(*benchmark::RegisterBenchmark("imaging/present/depth_meters", depth_meters_case, context));
    sized(*benchmark::RegisterBenchmark("imaging/present/unit_normals", filter_case, context, "unit_normals", Content::normals));
    std::ranges::for_each(present_modes, [&](const Present_mode& mode) { sized(*benchmark::RegisterBenchmark(std::format("imaging/present/present/{}", mode.name), present_case, context, mode)); });
}

}
