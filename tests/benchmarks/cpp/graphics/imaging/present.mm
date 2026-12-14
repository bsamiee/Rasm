#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>

#include <array>
#include <cstdint>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <variant>
#include <vector>

#include "cases.hpp"

extern "C" {
#include "graphics/imaging/present/guides.h"
#include "graphics/imaging/present/present.h"
}

namespace rasm::bench::imaging {

namespace {

using test::metal::Commit_mode;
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

constexpr std::array<Present_mode, 2> present_modes{
    Present_mode{.name = "imaging/present/render_hardware_linear", .software_linear = 0U},
    Present_mode{.name = "imaging/present/render_software_linear", .software_linear = 1U},
};

// --- [WORKLOADS] -----------------------------------------------------------------------

[[gnu::aligned(128)]] auto depth_meters_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(uploaded_value(harness, Depth_meters{.meters = 2.5F}),
            plane_of(harness, extent, MTLPixelFormatR32Float),
            r32_plane_of(harness, extent, 0U, 20.0F),
            r32_plane_of(harness, extent, 1U, 20.0F))
            .transform([&](const auto& held) {
                const auto& [params, output, first, second] = held;
                const auto frame = [&](id<MTLTexture> distances) {
                    return Dispatch{
                        .entry = "depth_meters",
                        .grid = extent.size(),
                        .buffers = {{.index = 0, .buffer = params}},
                        .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = distances}},
                    };
                };
                return Workload{
                    .frames = {{frame(first)}, {frame(second)}},
                    .output = output,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * sizeof(float) * 2U,
                    .complexity = extent.pixels(),
                };
            });
    });
}

[[gnu::aligned(128)]] auto unit_normals_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(plane_of(harness, extent, MTLPixelFormatRGBA32Float), image_of(harness, extent, 0U, Content::normals), image_of(harness, extent, 1U, Content::normals))
            .transform([&](const auto& held) {
                const auto& [output, first, second] = held;
                const auto frame = [&](id<MTLTexture> sums) {
                    return Dispatch{
                        .entry = "unit_normals",
                        .grid = extent.size(),
                        .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = sums}},
                    };
                };
                return Workload{
                    .frames = {{frame(first)}, {frame(second)}},
                    .output = output,
                    .pixels = extent.pixels(),
                    .bytes = extent.pixels() * texel_bytes * 2U,
                    .complexity = extent.pixels(),
                };
            });
    });
}

[[gnu::aligned(128)]] auto present_render_case(benchmark::State& state, const std::expected<std::shared_ptr<Bench_context>, std::string>& context, Present_uniforms uniforms, Commit_mode mode)
    -> void {
    const Extent extent = extent_of(state);
    run_workload(state, context, [&](const Compute_harness& harness) {
        return joined(uploaded_value(harness, uniforms), plane_of(harness, extent, MTLPixelFormatRGBA32Float, render_usage), image_of(harness, extent, 0U), image_of(harness, extent, 1U))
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
                    .mode = mode,
                    .include_counter_sample = mode == Commit_mode::stage_timestamps_precise,
                };
            });
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_present(const std::expected<std::shared_ptr<Bench_context>, std::string>& context) -> void {
    sized(*benchmark::RegisterBenchmark("imaging/present/depth_meters", depth_meters_case, context));
    sized(*benchmark::RegisterBenchmark("imaging/present/unit_normals", unit_normals_case, context));
    std::ranges::for_each(present_modes, [&](const Present_mode& mode) {
        sized(*benchmark::RegisterBenchmark(
            std::string{mode.name}, present_render_case, context, Present_uniforms{.opacity = 0.95F, .flipped = 0U, .software_linear = mode.software_linear}, Commit_mode::unmeasured));
    });
    sized(*benchmark::RegisterBenchmark(
              "imaging/stage_timing/present", present_render_case, context, Present_uniforms{.opacity = 1.0F, .flipped = 0U, .software_linear = 0U}, Commit_mode::stage_timestamps_precise),
        std::span{resolutions}.first<2U>());
}

}
