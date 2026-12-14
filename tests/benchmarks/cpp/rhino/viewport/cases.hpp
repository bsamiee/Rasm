#pragma once

#include <benchmark/state.h>

namespace rasm::bench::viewport {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto channels(benchmark::State& state) -> void;

auto depth_image_render(benchmark::State& state) -> void;

}
