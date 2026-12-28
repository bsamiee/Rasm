#include "fog.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"
#include "picture.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void effect_fog(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> behind [[texture(1)]],
    metal::texture2d<float, metal::access::read> depth [[texture(2)]],
    constant effect_sky_fog& fog [[buffer(0)]],
    constant effect_sky_lens& lens [[buffer(1)]]) {
    constexpr metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const uint2 position = grid_position();
    const uint2 size = texture_extent(output);
    const float2 at = shading::sample_position(position);
    const Ray sight = world_ray(lens.view, at);
    const float2 uv = at / float2(size);
    const float4 color = metal::is_null_texture(behind) ? float4(0.0F) : behind.sample(smooth, uv);
    const float distance = metal::is_null_texture(depth) ? INFINITY : scene_distance(lens, sight, depth, position, size);
    output.write(finished(fog_over(color, sight, world_ray(lens.view, at + float2(1.0F, 0.0F)), distance, uv, fog), lens), position);
}
