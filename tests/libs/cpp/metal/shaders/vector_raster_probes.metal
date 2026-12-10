#include "compute_shader_types.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

static_assert(sizeof(rasm_vector_tile_uniforms) == 32U && alignof(rasm_vector_tile_uniforms) == 16U);
static_assert(__builtin_offsetof(rasm_vector_tile_uniforms, background_color) == 0U && __builtin_offsetof(rasm_vector_tile_uniforms, viewport_width) == 16U
              && __builtin_offsetof(rasm_vector_tile_uniforms, viewport_height) == 20U && __builtin_offsetof(rasm_vector_tile_uniforms, tile_size) == 24U
              && __builtin_offsetof(rasm_vector_tile_uniforms, primitive_count) == 28U);
static_assert(sizeof(rasm_vector_primitive) == 64U && alignof(rasm_vector_primitive) == 16U);
static_assert(__builtin_offsetof(rasm_vector_primitive, bounds) == 0U && __builtin_offsetof(rasm_vector_primitive, fill_color) == 16U && __builtin_offsetof(rasm_vector_primitive, stroke_color) == 32U
              && __builtin_offsetof(rasm_vector_primitive, point_offset) == 48U && __builtin_offsetof(rasm_vector_primitive, point_count) == 52U
              && __builtin_offsetof(rasm_vector_primitive, stroke_width) == 56U && __builtin_offsetof(rasm_vector_primitive, fill_rule) == 60U);
static_assert(sizeof(rasm_vector_tile_bin) == 8U && alignof(rasm_vector_tile_bin) == 4U && __builtin_offsetof(rasm_vector_tile_bin, offset) == 0U
              && __builtin_offsetof(rasm_vector_tile_bin, count) == 4U);

#ifdef __METAL_VERSION__
#include "metal/shaders/compute/vector/vector_fill.metal"

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void vector_composite_probe(const device rasm_vector_primitive* primitives [[buffer(0)]],
                                       const device float2* fields [[buffer(1)]],
                                       const device float4* backdrops [[buffer(2)]],
                                       device float4* output [[buffer(3)]],
                                       uint i [[thread_position_in_grid]]) {
    output[i] = float4(composite_primitive(primitives[i], 1.0F)(half4(backdrops[i]), fields[i]));
}
#endif
