#pragma once

#include <benchmark/state.h>

#include <chrono>
#include <functional>

#include "graphics/denoising/denoiser.h"

namespace bench::denoising {

// --- [MODELS] --------------------------------------------------------------------------

struct Fixture_spec {
    metal_pixel_format format;
    metal_denoise_kind kind;
    metal_denoise_quality quality;
    metal_denoise_flags flags;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto execute(benchmark::State& state, Fixture_spec spec, std::function<std::chrono::steady_clock::time_point()> now) -> void;

auto commit(benchmark::State& state, Fixture_spec spec, std::function<std::chrono::steady_clock::time_point()> now) -> void;

}
