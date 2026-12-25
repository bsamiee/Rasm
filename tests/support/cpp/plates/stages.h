#pragma once

#include "graphics/materials/program.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Stage>
static auto formed(const void* record, Surface_state* states, const std::size_t count) -> void {
    const Stage stage = *static_cast<const Stage*>(record);
    for (std::size_t at = 0; at < count; ++at) {
        states[at] = stage(states[at]);
    }
}

#undef MATERIAL_STAGE
#define MATERIAL_STAGE(stage) \
    extern "C" [[gnu::visibility("default")]] void formed_##stage(const void* record, Surface_state* states, const std::size_t count) { formed<stage>(record, states, count); }
