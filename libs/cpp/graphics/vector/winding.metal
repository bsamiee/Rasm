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
    return vector_quad_vertex_eval(vertex_id, instance_id, uniforms, primitives[instance_id]);
}

[[fragment]] auto vector_winding_fragment(const Vector_quad_vertex_out in [[stage_in]],
                                          const device rasm_vector_primitive* const primitives [[buffer(1)]],
                                          const device uint32_t* const molecules [[buffer(2)]]) -> Vector_winding_out {
    return Vector_winding_out{float4(vector_field(primitives[in.primitive_index], molecules, in.sample_point), 0.0F, 1.0F)};
}

[[kernel, max_total_threads_per_threadgroup(32)]] void vector_tile_count(constant rasm_vector_tile_uniforms& uniforms [[buffer(0)]],
                                                                         const device rasm_vector_primitive* const primitives [[buffer(1)]],
                                                                         device rasm_vector_tile_bin* const bins [[buffer(3)]],
                                                                         const uint tile [[threadgroup_position_in_grid]],
                                                                         const uint lane [[thread_index_in_simdgroup]],
                                                                         const uint width [[threads_per_simdgroup]]) {
    const float2 low = vector_tile_origin(uniforms, tile);
    const float2 high = low + float(uniforms.tile_size);
    const auto count = [=](const auto& self, const uint primitive, const uint total) __attribute__((always_inline)) -> uint {
        const auto next = [=] {
            const uint value = total + uint(vector_reaches(primitives[primitive], low, high));
            return width < uniforms.primitive_count - primitive ? self(self, primitive + width, value) : value;
        };
        return primitive < uniforms.primitive_count ? next() : total;
    };
    const uint total = metal::simd_sum(count(count, lane, 0U));
    if (metal::simd_is_first()) {
        bins[tile] = rasm_vector_tile_bin{0U, total};
    }
}

[[kernel, max_total_threads_per_threadgroup(32)]] void vector_tile_prefix(constant rasm_vector_tile_uniforms& uniforms [[buffer(0)]],
                                                                          device rasm_vector_tile_bin* const bins [[buffer(3)]],
                                                                          const uint lane [[thread_index_in_simdgroup]],
                                                                          const uint width [[threads_per_simdgroup]]) {
    const uint2 extent = vector_tile_extent(uniforms);
    const uint count = extent.x * extent.y;
    const auto scan = [=](const auto& self, const uint first, const ulong base) __attribute__((always_inline)) -> void {
        const uint tile = first + lane;
        const uint value = tile < count ? bins[tile].count : 0U;
        const uint2 halves = (uint2(value) >> uint2(0U, 16U)) & 0xFFFFU;
        const uint2 prefix = metal::simd_prefix_exclusive_sum(halves);
        const uint2 totals = metal::simd_sum(halves);
        const ulong offset = base + ulong(prefix.x) + (ulong(prefix.y) << 16U);
        const ulong end = base + ulong(totals.x) + (ulong(totals.y) << 16U);
        if (tile < count) {
            bins[tile].offset = uint(metal::min(offset, ulong(UINT_MAX)));
        }
        if (width < count - first) {
            self(self, first + width, end);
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
                                                                           const uint width [[threads_per_simdgroup]]) {
    const float2 low = vector_tile_origin(uniforms, tile);
    const float2 high = low + float(uniforms.tile_size);
    const auto scatter = [primitives, indices, low, high, primitive_count = uniforms.primitive_count, lane, width](const auto& self, const uint first, const uint base)
                             __attribute__((always_inline)) -> void {
        const uint primitive = first + lane;
        const bool present = primitive < primitive_count && vector_reaches(primitives[primitive], low, high);
        const uint rank = metal::simd_prefix_exclusive_sum(uint(present));
        const uint end = base + metal::simd_sum(uint(present));
        if (present) {
            indices[base + rank] = primitive;
        }
        if (width < primitive_count - first) {
            self(self, first + width, end);
        }
    };
    if (bins[tile].count != 0U) {
        scatter(scatter, 0U, bins[tile].offset);
    }
}
