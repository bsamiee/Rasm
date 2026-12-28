#include "fog.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "picture.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void effect_fog(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> behind [[texture(1)]],
    metal::texture2d<float, metal::access::read> depth [[texture(2)]],
    constant effect_sky_fog& fog [[buffer(0)]],
    const device uchar* const fields [[buffer(1)]],
    constant effect_sky_lens& lens [[buffer(2)]]) {
    const uint2 position = grid_position();
    const uint2 size = texture_extent(output);
    const float2 at = shading::sample_position(position);
    const Fog_sight sight{world_ray(lens.view, at), world_ray(lens.view, at + float2(1.0F, 0.0F)), world_ray(lens.view, at + float2(0.0F, 1.0F))};
    const float2 uv = at / float2(size);
    const float4 color = sampled_or(behind, uv, float4(0.0F));
    const float distance = scene_distance(lens, sight.ray, depth, position, size);
    output.write(finished(fog_over(color, sight, distance, Fog_fields{Field_textures::behind(fields, float2(size)), uv}, fields, fog), lens), position);
}
