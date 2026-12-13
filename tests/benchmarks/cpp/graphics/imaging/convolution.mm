#include <benchmark/state.h>

#include <cstdint>
#include <expected>
#include <functional>
#include <optional>
#include <ranges>
#include <vector>

#include "cases.hpp"

namespace rasm::bench::imaging {

namespace {

using test::metal::Compute_harness;
using test::metal::Dispatch;
using test::metal::Step;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto binomial_of(std::uint32_t side) -> std::vector<float> {
    const auto row = std::ranges::fold_left(std::views::indices(side - 1U), std::vector{1.0F}, [](std::vector<float> held, std::size_t) {
        return std::views::indices(held.size() + 1U) | std::views::transform([&held](std::size_t at) { return (at < held.size() ? held[at] : 0.0F) + (at > 0U ? held[at - 1U] : 0.0F); })
               | std::ranges::to<std::vector>();
    });
    const float total = std::ranges::fold_left(row, 0.0F, std::plus{});
    return std::views::indices(row.size() * row.size()) | std::views::transform([&row, total](std::size_t at) { return row[at / row.size()] * row[at % row.size()] / (total * total); })
           | std::ranges::to<std::vector>();
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

template <std::uint32_t Side, bool Tiled>
[[gnu::noinline, gnu::aligned(128)]] auto convolution(benchmark::State& state) -> void {
    const Extent extent = extent_of(state);
    run_case(state, [&](const Compute_harness& harness) {
        return joined(uploaded(harness, std::array{centered(Side)}),
            uploaded(harness, std::array{rasm_metal_grid_origin{}}),
            uploaded(harness, binomial_of(Side)),
            plane_of(harness, extent, MTLPixelFormatRGBA32Float),
            image_of(harness, extent, 0U),
            image_of(harness, extent, 1U))
            .transform([&](const auto& held) {
                const auto& [window, origin, taps, output, first, second] = held;
                const auto frame = [&](id<MTLTexture> input) {
                    return std::vector<Step>{Dispatch{
                        .entry = Tiled ? "convolution_tiled" : "convolution",
                        .grid = extent.size(),
                        .buffers = {{.index = 0, .buffer = window}, {.index = 1, .buffer = origin}, {.index = 2, .buffer = taps}},
                        .textures = {{.index = 0, .texture = output}, {.index = 1, .texture = input}},
                        .threadgroup = Tiled ? std::optional{tile_group} : std::nullopt,
                    }};
                };
                return Workload{.frames = {frame(first), frame(second)}, .output = output, .bytes = extent.pixels() * texel_bytes * 2U, .complexity = extent.pixels()};
            });
    });
}

template auto convolution<3U, false>(benchmark::State& state) -> void;
template auto convolution<5U, false>(benchmark::State& state) -> void;
template auto convolution<9U, false>(benchmark::State& state) -> void;
template auto convolution<3U, true>(benchmark::State& state) -> void;
template auto convolution<5U, true>(benchmark::State& state) -> void;
template auto convolution<9U, true>(benchmark::State& state) -> void;

}
