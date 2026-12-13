#pragma once

#include <benchmark/state.h>

#include <chrono>

#include "graphics/denoising/denoiser.h"

namespace rasm::bench::denoising {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto execute(benchmark::State& state, rasm_metal_denoise_quality quality) -> void;

auto commit(benchmark::State& state, rasm_metal_denoise_quality quality, decltype(std::chrono::steady_clock::now)& now) -> void;

auto pipelined(benchmark::State& state) -> void;

}
