#pragma once

#include <algorithm>
#include <metal_stdlib>
#include <ranges>

#include "groups.h"

namespace graphics::emulation {

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Kernel>
auto dispatch(const uint3 extent, const Kernel& kernel, const uint workers = 0U) -> void {
    struct Grid {
        std::ranges::iota_view<uint, uint> columns;
        const Kernel& kernel;
    };

    const Grid grid{.columns = {0U, extent.x}, .kernel = kernel};
    emulation_rows_dispatch(
        extent.y,
        extent.z,
        workers,
        [](const void* const shared, const uint row, const uint layer) {
            const Grid& held = *static_cast<const Grid*>(shared);
            std::ranges::for_each(held.columns, [&](uint column) { held.kernel(uint3(column, row, layer)); });
        },
        &grid);
}

}
