#pragma once

#include <benchmark/state.h>

#include <chrono>
#include <functional>

#include "graphics/denoising/denoiser.h"

namespace rasm::bench::denoising {

// --- [MODELS] --------------------------------------------------------------------------

struct Fixture_spec {
    rasm_metal_pixel_format format;
    rasm_metal_denoise_kind kind;
    rasm_metal_denoise_quality quality;
    rasm_metal_denoise_flags flags;
    bool use_albedo;
    bool use_normal;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto execute(benchmark::State& state, Fixture_spec spec, std::function<std::chrono::steady_clock::time_point()> now) -> void;

auto commit(benchmark::State& state, Fixture_spec spec, std::function<std::chrono::steady_clock::time_point()> now) -> void;

auto pipelined(benchmark::State& state, std::function<std::chrono::steady_clock::time_point()> now) -> void;

auto metalfx_spatial(benchmark::State& state, std::function<std::chrono::steady_clock::time_point()> now) -> void;

auto metalfx_temporal(benchmark::State& state, std::function<std::chrono::steady_clock::time_point()> now) -> void;

}
