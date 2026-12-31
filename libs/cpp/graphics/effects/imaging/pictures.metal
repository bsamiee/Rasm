#include "graphics/effects/effect.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

#include "camera.h"
#include "film.h"
#include "pictures.h"
#include "warping.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [PICTURES]

INSTANTIATE_EFFECT(effect_image);
INSTANTIATE_EFFECT(effect_alpha_outline);
INSTANTIATE_EFFECT(effect_grade);
INSTANTIATE_EFFECT(effect_display);
INSTANTIATE_EFFECT(imaging_gain_map);
INSTANTIATE_EFFECT(imaging_adaptive_sharpen);
INSTANTIATE_EFFECT(imaging_edge_matte);
INSTANTIATE_EFFECT(imaging_deband);
INSTANTIATE_EFFECT(imaging_antialias);
INSTANTIATE_EFFECT(imaging_hatching);
INSTANTIATE_EFFECT(imaging_glitch_settings);

// --- [CAMERA]

INSTANTIATE_EFFECT(effect_shafts);
INSTANTIATE_EFFECT(effect_flare);

// --- [FILM]

INSTANTIATE_EFFECT(effect_worn_film);

// --- [WARPS]

INSTANTIATE_EFFECT(effect_warp);
INSTANTIATE_EFFECT(effect_ripples);
INSTANTIATE_EFFECT(effect_sort);
INSTANTIATE_EFFECT(effect_emboss);

// --- [LABELS]

[[kernel]] void effect_labels_placed(
    metal::texture2d<uint, metal::access::write> destination [[texture(0)]], metal::texture2d<uint, metal::access::read> source [[texture(1)]], constant float4& scene [[buffer(0)]]) {
    const uint2 at = grid_position();
    const uint2 extent = texture_extent(source);
    const float2 point = graphics::shading::sample_position(at) + scene.xy;
    const uint2 texel = uint2(metal::clamp(point * float2(extent) / scene.zw, float2(0.0F), float2(extent - 1U)));
    destination.write(source.read(texel), at);
}
