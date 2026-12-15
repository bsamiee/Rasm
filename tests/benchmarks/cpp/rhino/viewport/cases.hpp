#pragma once

#include <benchmark/state.h>

namespace rasm::bench::viewport {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto depth_scene_render(benchmark::State& state) -> void;

}
