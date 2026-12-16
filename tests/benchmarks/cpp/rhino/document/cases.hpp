#pragma once

#include <benchmark/state.h>

#include <cstdint>

namespace rasm::bench::document {

// --- [CONSTANTS] -----------------------------------------------------------------------

inline constexpr std::uint32_t document_seed = 0xD0C5'2026U;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto overrides_read(benchmark::State& state) -> void;

auto text_mesh_create(benchmark::State& state) -> void;

}
