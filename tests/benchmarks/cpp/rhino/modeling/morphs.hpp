#pragma once

#include <benchmark/state.h>

namespace bench::modeling {

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto morph_points(benchmark::State& state) -> void;

auto morph_mesh(benchmark::State& state) -> void;

}
