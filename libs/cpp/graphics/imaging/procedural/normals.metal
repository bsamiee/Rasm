#include <metal_stdlib>

#include "graphics/imaging/finish/television.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/sampling.h"

#pragma METAL fp math_mode(relaxed)

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void normals(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], constant rasm_metal_normals_parameters& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const uint line = parameters.has_lines != 0U ? scanline(position.y, parameters.lines, output.get_height()) : position.y;
    output.write(normal_draws(int4(int(position.x), int(line), 0, 0), seeded(parameters.seed)), position);
}

[[kernel]] void tiled(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], constant rasm_metal_tiled_parameters& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float2 tile = float2(texture_extent(parameters.tile));
    const float2 offset = parameters.has_seed != 0U ? metal::floor(unit_draws(int4(0), seeded(parameters.seed)).xy * tile) : float2(0.0F);
    output.write(
        bilinear(parameters.tile, transform(parameters.frame) * float3(float2(position) + 0.5F, 1.0F), rasm_metal_wrap_mode_code_periodic, rasm_metal_wrap_mode_code_periodic, offset), position);
}

[[kernel]] void noise(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], constant rasm_metal_noise_parameters& parameters [[buffer(0)]], const uint2 position [[thread_position_in_grid]]) {
    const float2 point = transform(parameters.frame) * float3(float2(position) + 0.5F, 1.0F);
    output.write(float4(float3(noise_sample(parameters.source, float4(point, 0.0F, 0.0F), seeded(parameters.seed)).value), 1.0F), position);
}
