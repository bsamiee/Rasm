#pragma once

#include <benchmark/state.h>

namespace bench::modeling {

// --- [BENCHMARKS] ----------------------------------------------------------------------

auto mesh_difference(benchmark::State& state) -> void;

auto subd_copies(benchmark::State& state) -> void;

}
