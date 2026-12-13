#pragma once

#include <benchmark/state.h>

#include <cstdint>

#include "images.hpp"

namespace rasm::bench::imaging {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto convolution(benchmark::State& state, std::uint32_t side, bool tiled) -> void;

auto histogram(benchmark::State& state, Content content) -> void;

auto luminance_samples(benchmark::State& state) -> void;

auto row_sort(benchmark::State& state) -> void;

auto bokeh_gather(benchmark::State& state) -> void;

auto kuwahara_quadrants(benchmark::State& state) -> void;

auto kuwahara_sectors(benchmark::State& state) -> void;

auto bloom(benchmark::State& state) -> void;

auto copy(benchmark::State& state) -> void;

}
