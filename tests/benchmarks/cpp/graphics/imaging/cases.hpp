#pragma once

#include <benchmark/state.h>

#include <cstdint>

#include "images.hpp"

namespace rasm::bench::imaging {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <std::uint32_t Side, bool Tiled>
auto convolution(benchmark::State& state) -> void;

template <Content Shape>
auto histogram(benchmark::State& state) -> void;

auto luminance_samples(benchmark::State& state) -> void;

auto row_sort(benchmark::State& state) -> void;

auto bokeh_gather(benchmark::State& state) -> void;

auto kuwahara_quadrants(benchmark::State& state) -> void;

auto kuwahara_sectors(benchmark::State& state) -> void;

auto bloom(benchmark::State& state) -> void;

auto copy(benchmark::State& state) -> void;

}
