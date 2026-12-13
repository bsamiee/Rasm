#include <benchmark/state.h>

#include <array>
#include <bit>
#include <cstdint>
#include <expected>
#include <ranges>
#include <variant>
#include <vector>

#include "cases.hpp"

extern "C" {
#include "graphics/imaging/analysis/sorting.h"
}

namespace rasm::bench::imaging {

namespace {

using test::metal::Compute_harness;
using test::metal::Dispatch;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto network_of(std::uint32_t width) -> std::vector<std::array<std::uint32_t, 2>> {
    const auto levels = static_cast<std::uint32_t>(std::bit_width(width - 1U));
    return std::views::iota(0U, levels)
           | std::views::transform([](std::uint32_t level) {
                 return std::views::iota(0U, level + 1U) | std::views::reverse | std::views::transform([level](std::uint32_t step) { return std::array{1U << (level + 1U), 1U << step}; });
             })
           | std::views::join
           | std::ranges::to<std::vector>();
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto row_sort(benchmark::State& state) -> void {
    const Extent extent = extent_of(state);
    const Extent padded{.width = std::bit_ceil(extent.width), .height = extent.height};
    const auto network = network_of(extent.width);
    run_case(state, [&](const Compute_harness& harness) {
        const Spans_parameters parameters{
            .axis = {.x = 0.0F, .y = 0.0F, .z = 1.0F},
            .style = {.saturation_scale = 1.0F, .style = grading_style_code_video, .encoding = {}},
            .luminance = {.x = 0.2126F, .y = 0.7152F, .z = 0.0722F},
            .low = 0.2F,
            .high = 0.8F,
            .descending = 0U,
        };
        return joined(uploaded(harness, std::array{parameters}),
            uploaded(harness, network),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            plane_of(harness, padded, MTLPixelFormatRGBA32Float),
            plane_of(harness, padded, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U))
            .transform([&](const auto& held) {
                const auto& [settings, stages, keys, even, odd, first, second] = held;
                const std::array pair{even, odd};
                const auto frame = [&](id<MTLTexture> input) {
                    return std::views::indices(network.size() + 1U) | std::views::transform([&](std::size_t pass) -> std::variant<test::metal::Dispatch, test::metal::Fill, test::metal::Copy> {
                        return pass == 0U ? Dispatch{.entry = "spans",
                                                .grid = extent.size(),
                                                .buffers = {{.index = 0, .buffer = settings}},
                                                .textures = {{.index = 0, .texture = keys}, {.index = 1, .texture = input}},
                                            }
                                          : Dispatch{.entry = "image_row_sort",
                                                .grid = padded.size(),
                                                .buffers = {{.index = 0, .buffer = stages, .offset = (pass - 1U) * sizeof(network[0])}},
                                                .textures = {{.index = 0, .texture = pair[(pass - 1U) % 2U]}, {.index = 1, .texture = pass == 1U ? keys : pair[pass % 2U]}},
                                            };
                    }) | std::ranges::to<std::vector>();
                };
                return Workload{
                    .frames = {frame(first), frame(second)},
                    .output = network.empty() ? keys : pair[(network.size() - 1U) % 2U],
                    .bytes = ((extent.pixels() * 2U) + (padded.pixels() * 3U * network.size())) * texel_bytes,
                    .complexity = extent.pixels(),
                };
            });
    });
}

}
