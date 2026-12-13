#pragma once

#include <benchmark/state.h>

#include "graphics/denoising/denoiser.h"

namespace rasm::bench::denoising {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <rasm_metal_denoise_quality Quality>
auto execute(benchmark::State& state) -> void;

template <rasm_metal_denoise_quality Quality>
auto commit(benchmark::State& state) -> void;

auto pipelined(benchmark::State& state) -> void;

}
