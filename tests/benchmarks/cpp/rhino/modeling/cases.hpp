#pragma once

#include <benchmark/state.h>

#include <cstdint>
#include <optional>

#include "rhino/modeling/modeling.h"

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

auto track(benchmark::State& state, bool absolute) -> void;

auto field(benchmark::State& state, std::optional<rasm_rhino_mesh_field> quantity) -> void;

auto proximity(benchmark::State& state, bool threaded) -> void;

auto points_morph(benchmark::State& state, Morph kind) -> void;

auto cage_refine(benchmark::State& state) -> void;

}
