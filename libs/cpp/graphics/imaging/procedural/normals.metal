#include <metal_stdlib>

#include "graphics/imaging/finish/television.h"
#include "graphics/imaging/grid.h"
#include "graphics/shading/geometry.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/sampling.h"

static inline auto field_point(const metal_packed_float3x2 frame, const uint2 position) -> float2 { return transform(frame) * float3(shading::sample_position(position), 1.0F); }

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void normals(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant metal_normals_parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const uint line = parameters.has_lines != 0U ? scanline(position.y, parameters.lines, output.get_height()) : position.y;
    output.write(normal_draws(int4(int(position.x), int(line), 0, 0), seeded(parameters.seed)), position);
}

[[kernel]] void tiled(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant metal_tiled_parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 offset = parameters.has_seed != 0U ? metal::floor(unit_draws(int4(0), seeded(parameters.seed)).xy * float2(texture_extent(parameters.tile))) : float2(0.0F);
    output.write(bilinear(parameters.tile, field_point(parameters.frame, position), metal_wrap_mode_code_periodic, metal_wrap_mode_code_periodic, offset), position);
}

[[kernel]] void noise(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], constant metal_noise_parameters& parameters [[buffer(0)]], constant metal_grid_origin& origin [[buffer(1)]]) {
    const uint2 position = grid_position(origin);
    const float4 point(field_point(parameters.frame, position), 0.0F, parameters.fourth_coordinate);
    output.write(float4(float3(noise_sample(parameters.source, point, seeded(parameters.seed)).value), 1.0F), position);
}
