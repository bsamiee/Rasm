#pragma once

#include <benchmark/state.h>

#include <cstdint>

namespace rasm::bench::render {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Transfer : std::uint8_t { write, read };

// --- [OPERATIONS] ----------------------------------------------------------------------

auto channels(benchmark::State& state, Transfer transfer) -> void;

}
