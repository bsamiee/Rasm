#pragma once

#include <benchmark/state.h>

#include <cstdint>

namespace rasm::bench::modeling {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Morph : std::uint8_t {
    bend,
    flow,
    lattice,
};

// --- [CONSTANTS] -----------------------------------------------------------------------

inline constexpr std::uint32_t modeling_seed = 0x30D1'2026U;

// --- [OPERATIONS] ----------------------------------------------------------------------

template <Morph Kind>
auto points_morph(benchmark::State& state, Morph kind) -> void;

auto cage_refine(benchmark::State& state) -> void;

}
