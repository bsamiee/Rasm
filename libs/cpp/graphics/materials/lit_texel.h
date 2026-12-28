#pragma once

#ifdef __METAL_VERSION__
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/flakes.h"
#include "graphics/shading/surfaces/lit_surface.h"
#include "texel.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] static inline auto lit_surface(
    const thread material_texel& texel, const shading::Tangent_plane plane, const float3 toward, const shading::Glints glints = {}, const bool walks = false) -> shading::Lit_surface {
    const shading::Surface_relief relief{
        .base = {float2(texel.slope), texel.slope_variance, float2(texel.slope_covariance)},
        .coat = {float2(texel.coat_slope), texel.coat_slope_variance, float2(texel.coat_slope_covariance)},
        .spread_slope = float2(texel.spread_slope),
        .sky = float3(texel.sky),
        .visibility = texel.visibility,
        .coat_depth = metal::fdim(texel.coat_height, texel.height),
        .wall = float4(float2(texel.wall), texel.wall_lean, texel.wall_roughness),
        .wall_depth = texel.wall_depth,
        .wall_share = texel.wall_share,
    };
    return shading::Lit_surface::facing(texel.surface, relief, plane, toward, glints, walks);
}

#endif
