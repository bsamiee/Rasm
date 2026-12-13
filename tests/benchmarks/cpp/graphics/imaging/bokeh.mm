#include <benchmark/state.h>

#include <array>
#include <cstdint>
#include <expected>
#include <ranges>
#include <vector>

#include "bench/deterministic_lcg.hpp"
#include "cases.hpp"

extern "C" {
#include "graphics/imaging/optics/bokeh.h"
}

namespace rasm::bench::imaging {

namespace {

using test::metal::Compute_error;
using test::metal::Compute_harness;
using test::metal::Dispatch;
using test::metal::Step;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto radii_of(const Compute_harness& harness, Extent extent, float radius) -> std::expected<id<MTLTexture>, Compute_error> {
    Deterministic_lcg lcg{imaging_seed ^ extent.width ^ static_cast<std::uint32_t>(radius)};
    const auto radii =
        std::views::indices(extent.pixels()) | std::views::transform([&](std::size_t) { return radius * static_cast<float>(0.5 + (0.5 * lcg.next_unit())); }) | std::ranges::to<std::vector>();
    return harness.texture(extent.size(), MTLPixelFormatR32Float, sampled_usage, std::as_bytes(std::span{radii}));
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto bokeh_gather(benchmark::State& state) -> void {
    const Extent extent = extent_of(state);
    const auto radius = static_cast<float>(state.range(2));
    run_case(state, [&](const Compute_harness& harness) {
        const rasm_metal_bokeh_gather_parameters parameters{
            .iris = {.blades = 6, .rotation = 0.0F, .roundness = 0.5F, .obstruction = 0.0F, .squeeze = 1.0F, .circumradius = 1.0F},
            .fringe = 0.0F,
            .cap = radius,
        };
        const std::array<float, 1> nearest{radius * 0.5F};
        return joined(uploaded(harness, std::array{parameters}),
            uploaded(harness, std::array{rasm_metal_grid_origin{}}),
            radii_of(harness, extent, radius),
            harness.texture(MTLSizeMake(1, 1, 1), MTLPixelFormatR32Float, sampled_usage, std::as_bytes(std::span{nearest})),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U))
            .transform([&](const auto& held) {
                const auto& [settings, origin, radii, minimum, output, first, second] = held;
                const auto frame = [&](id<MTLTexture> source) {
                    return std::vector<Step>{
                        Dispatch{
                            .entry = "bokeh_gather",
                            .grid = extent.size(),
                            .buffers = {{.index = 0, .buffer = settings}, {.index = 1, .buffer = origin}},
                            .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = source}, {.index = 2, .texture = radii}, {.index = 3, .texture = minimum}},
                        },
                    };
                };
                return Workload{.frames = {frame(first), frame(second)}, .output = output, .bytes = extent.pixels() * (texel_bytes * 2U + sizeof(float)), .complexity = extent.pixels()};
            });
    });
}

}
