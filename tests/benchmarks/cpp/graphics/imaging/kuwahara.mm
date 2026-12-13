#include <benchmark/state.h>

#include <array>
#include <cstdint>
#include <expected>
#include <ranges>
#include <vector>

#include "cases.hpp"

extern "C" {
#include "graphics/imaging/optics/kuwahara.h"
}

namespace rasm::bench::imaging {

namespace {

using test::metal::Compute_error;
using test::metal::Compute_harness;
using test::metal::Dispatch;
using test::metal::Gpu_interval;
using test::metal::Step;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::int32_t quadrant_reach = 4;
constexpr Kuwahara_sectors_parameters sector_settings{.radius = 6.0F, .sharpness = 8.0F, .eccentricity = 1.0F};
constexpr std::array<float, 18> scharr_gradients{
    3.0F / 32.0F,
    0.0F,
    -3.0F / 32.0F,
    10.0F / 32.0F,
    0.0F,
    -10.0F / 32.0F,
    3.0F / 32.0F,
    0.0F,
    -3.0F / 32.0F,
    3.0F / 32.0F,
    10.0F / 32.0F,
    3.0F / 32.0F,
    0.0F,
    0.0F,
    0.0F,
    -3.0F / 32.0F,
    -10.0F / 32.0F,
    -3.0F / 32.0F,
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto kuwahara_quadrants(benchmark::State& state) -> void {
    const Extent extent = extent_of(state);
    run_case(state, [&](const Compute_harness& harness) {
        return joined(uploaded(harness, std::array{Kuwahara_quadrants_parameters{.reach = quadrant_reach}}),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U),
            image_of(harness, extent, 2U),
            image_of(harness, extent, 3U))
            .transform([&](const auto& held) {
                const auto& [settings, output, first_means, second_means, first_squares, second_squares] = held;
                const auto frame = [&](id<MTLTexture> means, id<MTLTexture> squares) {
                    return std::vector<Step>{
                        Dispatch{
                            .entry = "kuwahara_quadrants",
                            .grid = extent.size(),
                            .buffers = {{.index = 0, .buffer = settings}},
                            .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = means}, {.index = 2, .texture = squares}},
                        },
                    };
                };
                return Workload{
                    .frames = {frame(first_means, first_squares), frame(second_means, second_squares)},
                    .output = output,
                    .bytes = extent.pixels() * texel_bytes * 3U,
                    .complexity = extent.pixels(),
                };
            });
    });
}

[[gnu::aligned(128)]] auto kuwahara_sectors(benchmark::State& state) -> void {
    const Extent extent = extent_of(state);
    run_case(state, [&](const Compute_harness& harness) {
        return joined(uploaded(harness, std::array{sector_settings}),
            uploaded(harness, std::array{rasm_metal_grid_origin{}}),
            uploaded(harness, std::array{centered(3U)}),
            uploaded(harness, scharr_gradients),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U))
            .and_then([&](const auto& held) -> std::expected<Workload, Compute_error> {
                const auto& [settings, origin, window, gradients, output, first_structure, second_structure, first, second] = held;
                const auto tensor = [&](id<MTLTexture> source, id<MTLTexture> structure) {
                    return Step{Dispatch{
                        .entry = "convolution_tensor_tiled",
                        .grid = extent.size(),
                        .buffers = {{.index = 0, .buffer = window}, {.index = 1, .buffer = origin}, {.index = 2, .buffer = gradients}},
                        .textures = {{.index = 0, .texture = structure}, {.index = 1, .texture = source}},
                        .threadgroup = tile_group,
                    }};
                };
                const auto frame = [&](id<MTLTexture> source, id<MTLTexture> structure) {
                    return std::vector<Step>{
                        Dispatch{
                            .entry = "kuwahara_sectors",
                            .grid = extent.size(),
                            .buffers = {{.index = 0, .buffer = settings}, {.index = 1, .buffer = origin}},
                            .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = source}, {.index = 2, .texture = structure}},
                        },
                    };
                };
                const std::array structures{tensor(first, first_structure), tensor(second, second_structure)};
                return harness.run(structures).transform([&](Gpu_interval) {
                    return Workload{
                        .frames = {frame(first, first_structure), frame(second, second_structure)},
                        .output = output,
                        .bytes = extent.pixels() * texel_bytes * 3U,
                        .complexity = extent.pixels(),
                    };
                });
            });
    });
}

}
