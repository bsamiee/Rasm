#pragma once

#include <benchmark/state.h>

#include <cstdint>

namespace rasm::bench::modeling {

// --- [CONSTANTS] -----------------------------------------------------------------------

inline constexpr std::uint32_t modeling_seed = 0x30D1'2026U;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto edge_slider_track(benchmark::State& state, bool absolute) -> void;

auto points_morph(benchmark::State& state) -> void;

auto cage_refine(benchmark::State& state, std::int32_t axis) -> void;

}
