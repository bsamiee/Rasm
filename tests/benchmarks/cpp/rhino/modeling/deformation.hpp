#pragma once

#include <benchmark/state.h>

#include <cstdint>

namespace bench::modeling {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Cage_axis : std::uint8_t { r, s, t };

// --- [CONSTANTS] -----------------------------------------------------------------------

inline constexpr std::uint32_t deformation_seed = 0x517CC1B7U;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto cage_refine(benchmark::State& state, Cage_axis axis) -> void;

auto morph_apply(benchmark::State& state) -> void;

}
