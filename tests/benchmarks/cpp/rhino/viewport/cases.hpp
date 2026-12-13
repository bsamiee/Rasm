#pragma once

#include <benchmark/state.h>

namespace rasm::bench::viewport {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto depth_image_render(benchmark::State& state) -> void;

}
