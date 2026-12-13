#include <metal_stdlib>

#include "graphics/vector/vector.h"

// --- [MODELS] --------------------------------------------------------------------------

struct Vector_winding_out {
    float4 winding [[color(1)]];
};

// --- [COMPOSITION] ---------------------------------------------------------------------

[[vertex]] auto vector_quad_vertex(const uint vertex_id [[vertex_id]],
    const uint instance_id [[instance_id]],
    constant rasm_vector_tile_uniforms& uniforms [[buffer(0)]],
    const device rasm_vector_primitive* const primitives [[buffer(1)]]) -> Vector_quad_vertex_out {
    const bool2 upper = bool2((uint2(vertex_id) >> uint2(0U, 1U)) & 1U);
    const float4 bounds = vector_padded_bounds(primitives[instance_id]);
    const float2 pixel = metal::select(bounds.xy, bounds.zw, upper);
    const float2 viewport = float2(metal::max(uint2(uniforms.viewport_width, uniforms.viewport_height), 1U));
    const float2 ndc = (pixel / viewport) * 2.0F - 1.0F;
    return Vector_quad_vertex_out{float4(ndc.x, -ndc.y, 0.0F, 1.0F), pixel, instance_id};
}

[[fragment]] auto vector_winding_fragment(
    const Vector_quad_vertex_out in [[stage_in]], const device rasm_vector_primitive* const primitives [[buffer(1)]], const device uint32_t* const molecules [[buffer(2)]]) -> Vector_winding_out {
    return Vector_winding_out{float4(vector_field(primitives[in.primitive_index], molecules, in.sample_point), 0.0F, 1.0F)};
}

[[kernel, max_total_threads_per_threadgroup(32)]] void vector_tile_count(constant rasm_vector_tile_uniforms& uniforms [[buffer(0)]],
    const device rasm_vector_primitive* const primitives [[buffer(1)]],
    device rasm_vector_tile_bin* const bins [[buffer(3)]],
    const uint tile [[threadgroup_position_in_grid]],
    const uint lane [[thread_index_in_simdgroup]],
    const uint width [[threads_per_threadgroup]]) {
    const float2 low = vector_tile_origin(uniforms, tile);
    const float2 high = low + float(uniforms.tile_size);
    const auto count = [=](const auto& self, const uint primitive, const uint total) __attribute__((always_inline)) -> uint {
        const bool available = primitive < uniforms.primitive_count;
        const uint next = total + uint(available && vector_reaches(primitives[primitive], low, high));
        return available && width < uniforms.primitive_count - primitive ? self(self, primitive + width, next) : next;
    };
    const uint total = metal::simd_sum(count(count, lane, 0U));
    if (metal::simd_is_first()) {
        bins[tile] = rasm_vector_tile_bin{0U, total};
    }
}

[[kernel, max_total_threads_per_threadgroup(32)]] void vector_tile_prefix(constant rasm_vector_tile_uniforms& uniforms [[buffer(0)]],
    device rasm_vector_tile_bin* const bins [[buffer(3)]],
    const uint lane [[thread_index_in_simdgroup]],
    const uint width [[threads_per_threadgroup]]) {
    const uint2 extent = vector_tile_extent(uniforms);
    const uint count = extent.x * extent.y;
    const auto scan = [&](const auto& self, const uint first, const ulong base) -> void {
        if (first < count) {
            const bool present = lane < count - first;
            const uint value = present ? bins[first + lane].count : 0U;
            const uint2 halves = (uint2(value) >> uint2(0U, 16U)) & 0xFFFFU;
            const uint2 prefix = metal::simd_prefix_exclusive_sum(halves);
            const uint2 totals = metal::simd_broadcast(prefix + halves, ushort(width - 1U));
            const ulong offset = base + ulong(prefix.x) + (ulong(prefix.y) << 16U);
            if (present) {
                bins[first + lane].offset = uint(metal::min(offset, ulong(UINT_MAX)));
            }
            [[clang::musttail]] return self(self, first + metal::min(width, count - first), base + ulong(totals.x) + (ulong(totals.y) << 16U));
        }
    };
    scan(scan, 0U, 0UL);
}

[[kernel, max_total_threads_per_threadgroup(32)]] void vector_tile_scatter(constant rasm_vector_tile_uniforms& uniforms [[buffer(0)]],
    const device rasm_vector_primitive* const primitives [[buffer(1)]],
    const device rasm_vector_tile_bin* const bins [[buffer(3)]],
    device uint* const indices [[buffer(4)]],
    const uint tile [[threadgroup_position_in_grid]],
    const uint lane [[thread_index_in_simdgroup]],
    const uint width [[threads_per_threadgroup]]) {
    const float2 low = vector_tile_origin(uniforms, tile);
    const float2 high = low + float(uniforms.tile_size);
    const rasm_vector_tile_bin bin = bins[tile];
    const uint limit = bin.count == 0U ? 0U : uniforms.primitive_count;
    const auto scatter = [&](const auto& self, const uint first, const uint base) -> void {
        if (first < limit) {
            const uint primitive = first + lane;
            const bool present = lane < limit - first && vector_reaches(primitives[primitive], low, high);
            const uint rank = metal::simd_prefix_exclusive_sum(uint(present));
            const uint count = metal::simd_broadcast(rank + uint(present), ushort(width - 1U));
            if (present) {
                indices[base + rank] = primitive;
            }
            [[clang::musttail]] return self(self, first + metal::min(width, limit - first), base + count);
        }
    };
    scatter(scatter, 0U, bin.offset);
}
