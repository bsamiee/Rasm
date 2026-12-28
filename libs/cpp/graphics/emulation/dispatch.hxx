#pragma once

#include <metal_stdlib>

#include "groups.h"

namespace graphics::emulation {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Step>
auto each(const uint count, const Step step) -> void {
    for (uint at = 0U; at < count; ++at) {
        step(at);
    }
}

template <typename Kernel>
auto dispatch(const uint3 extent, const Kernel& kernel, const uint workers = 0U) -> void {
    struct Grid {
        uint3 extent;
        const Kernel& kernel;
    };

    const Grid grid{extent, kernel};
    emulation_rows_dispatch(
        extent.y * extent.z,
        workers,
        [](const void* const shared, const uint row) {
            const Grid& held = *static_cast<const Grid*>(shared);
            each(held.extent.x, [&](const uint column) { held.kernel(uint3(column, row % held.extent.y, row / held.extent.y)); });
        },
        &grid);
}

}
