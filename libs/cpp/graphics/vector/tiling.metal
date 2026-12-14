#include <metal_stdlib>

#include "graphics/vector/vector.h"

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void vector_tile_bins(constant rasm_vector_tile_uniforms& uniforms [[buffer(0)]],
    const device rasm_vector_tile_range* const ranges [[buffer(1)]],
    device rasm_vector_tile_bin* const bins [[buffer(2)]],
    device uint* const indices [[buffer(3)]],
    const uint2 tile [[thread_position_in_grid]],
    const uint2 grid [[threads_per_grid]]) {
    const auto tallied = [=](const auto& self, const uint2 held, const uint primitive) -> uint2 {
        const auto share = [=] {
            const rasm_vector_tile_range range = ranges[primitive];
            const bool2 within = tile - range.first < range.extent;
            const uint2 passed = metal::min(metal::subsat(tile, range.first), range.extent);
            return uint2(passed.y * range.extent.x + metal::select(0U, passed.x, within.y), uint(metal::all(within)));
        };
        return primitive < uniforms.primitive_count ? self(self, held + share(), primitive + 1U) : held;
    };
    const uint2 bin = tallied(tallied, uint2(0U), 0U);
    const auto filed = [=](const auto& self, const uint slot, const uint primitive) -> uint {
        const auto kept = [=] {
            indices[slot] = primitive;
            return slot + 1U;
        };
        return slot < bin.x + bin.y ? self(self, metal::all(tile - ranges[primitive].first < ranges[primitive].extent) ? kept() : slot, primitive + 1U) : slot;
    };
    filed(filed, bin.x, 0U);
    bins[tile.y * grid.x + tile.x] = rasm_vector_tile_bin{bin.x, bin.y};
}
