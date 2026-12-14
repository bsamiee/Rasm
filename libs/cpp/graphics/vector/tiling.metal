#include <metal_stdlib>

#include "graphics/vector/vector.h"

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel, required_threads_per_threadgroup(32, 1, 1)]] void vector_tile_bins(constant rasm_vector_tile_uniforms& uniforms [[buffer(0)]],
    const device rasm_vector_tile_range* const ranges [[buffer(1)]],
    device rasm_vector_tile_bin* const bins [[buffer(2)]],
    device uint* const indices [[buffer(3)]],
    const uint2 tile [[threadgroup_position_in_grid]],
    const uint2 grid [[threadgroups_per_grid]],
    const uint lane [[thread_index_in_simdgroup]],
    const uint lanes [[threads_per_simdgroup]]) {
    const auto tallied = [&](const auto& self, const uint2 held, const uint primitive) -> uint2 {
        const auto share = [&] {
            const rasm_vector_tile_range range = ranges[primitive];
            const bool2 within = tile - range.first < range.extent;
            const uint2 passed = metal::min(metal::subsat(tile, range.first), range.extent);
            return uint2(passed.y * range.extent.x + metal::select(0U, passed.x, within.y), uint(metal::all(within)));
        };
        return primitive < uniforms.primitive_count ? self(self, held + share(), primitive + lanes) : held;
    };
    const uint2 bin = metal::simd_sum(tallied(tallied, uint2(0U), lane));
    const auto filed = [&](const auto& self, const uint slot, const uint primitive) -> uint {
        const auto kept = [&] {
            const bool held = primitive < uniforms.primitive_count && metal::all(tile - ranges[primitive].first < ranges[primitive].extent);
            const uint rank = metal::simd_prefix_exclusive_sum(uint(held));
            const auto stored = [&] {
                indices[slot + rank] = primitive;
                return 1U;
            };
            return metal::simd_sum(held ? stored() : 0U);
        };
        return slot < bin.x + bin.y ? self(self, slot + kept(), primitive + lanes) : slot;
    };
    filed(filed, bin.x, lane);
    bins[tile.y * grid.x + tile.x] = rasm_vector_tile_bin{bin.x, bin.y};
}
