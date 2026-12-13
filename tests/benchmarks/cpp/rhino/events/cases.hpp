#pragma once

#include <benchmark/state.h>

namespace rasm::bench::events {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto deliver_to(benchmark::State& state) -> void;

}
