#pragma once

#include <metal_stdlib>

#include "graphics/effects/blur.h"
#include "graphics/effects/effect.h"
#include "graphics/shading/textures.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto blur_raster_coverage(const metal::texture2d<float> image, const float2 uv, const float2 extent, const shader_blur_raster field) -> float {
    const float2 size = field.extent.zw;
    const float2 local = (0.5F + (uv - 0.5F) * coverage_scale(field.fit, extent, size)) * size - 0.5F;
    const auto interpolated = [&]() {
        const float2 corner = metal::floor(local);
        const float2 share = local - corner;
        const float2 low = (1.0F - share) * float2(corner >= 0.0F);
        const float2 high = share * float2(corner + 1.0F < size);
        const auto pair = [&, at = int2(field.extent.xy + corner)](const int row) {
            const auto texels = image.block_read<2, 1>(edge_texels, at, int2(0, row));
            return float2(texels.value<0, 0>()[field.channel], texels.value<1, 0>()[field.channel]);
        };
        const float4 weights = float4(low.x, high.x, low.x, high.x) * float4(low.yy, high.yy);
        const float4 corners(pair(0), pair(1));
        const float value = metal::dot(corners, weights);
        const float covered = metal::dot(weights, float4(1.0F));
        const float edge = field.feather * 0.5F;
        return edge > 0.0F ? covered * metal::smoothstep(-edge, edge, -value / metal::max(covered, FLT_MIN)) : metal::saturate(value);
    };
    return metal::all(local > -1.0F) && metal::all(local < size) ? interpolated() : 0.0F;
}
