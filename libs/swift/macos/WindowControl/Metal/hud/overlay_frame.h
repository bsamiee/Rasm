#pragma once

#include <metal_stdlib>

#include "graphics/shading/fields.h"
#include "graphics/shading/random/sequences.h"
#include "overlays.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Overlay_vertex_out {
    float4 position [[position]];
    float2 point;
    uint instance_index [[flat]];
    float points_per_pixel [[flat]];
};

static_assert(sizeof(Overlay_vertex_out) == 32U, "Overlay_vertex_out layout");

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto overlay_vertex(const float2 point, const uint instance_index, constant overlay_viewport& viewport) -> Overlay_vertex_out {
    const float2 ndc = point * viewport.inv_size * 2.0F - 1.0F;
    return Overlay_vertex_out{float4(ndc.x, -ndc.y, 0.0F, 1.0F), point, instance_index, viewport.inv_pixel_scale};
}

static inline auto overlay_rect_vertex(const uint vertex_id, const float2 low, const float2 high, const uint instance_index, constant overlay_viewport& viewport) -> Overlay_vertex_out {
    return overlay_vertex(metal::mix(low, high, float2(uint2(vertex_id, vertex_id >> 1U) & 1U)), instance_index, viewport);
}

static inline auto overlay_compact_glow(const float distance, const float extent) -> half {
    const float t = extent > 0.0F ? metal::saturate(1.0F - metal::max(distance, 0.0F) / extent) : 0.0F;
    return half(t * t * t);
}

static inline auto overlay_corner_inset(const float radius, const float half_extent) -> float {
    const float extent = metal::clamp(radius * squircle_extent, 0.0F, half_extent);
    return extent * (1.0F - metal::fast::exp2(-1.0F / squircle_exponent));
}

static inline auto overlay_shadow_extent(const float feather) -> float { return metal::max(feather, 0.5F) * float(overlay_standard_falloff_extent); }

static inline auto overlay_shadow(const float distance, const float feather) -> half {
    const float extent = overlay_shadow_extent(feather);
    return distance < extent ? half(metal::saturate(sdf_analytic_shadow(distance, feather) - sdf_analytic_shadow(extent, feather))) : 0.0H;
}

static inline auto overlay_dither(const float2 position) -> half3 { return half3((sample_sequence(uint2(position), 0U, 0U).triple(0U) - 0.5F) / float(UCHAR_MAX)); }

static inline auto overlay_effective_alpha(const half alpha, const bool reduce_transparency) -> half { return metal::select(alpha, half(alpha > 0.0H), reduce_transparency); }

static inline auto overlay_aa_width(const float distance, const float points_per_pixel) -> float { return metal::max(metal::fwidth(distance), points_per_pixel); }

static inline auto overlay_light_direction(const overlay_lighting lighting) -> float2 { return float2(lighting.direction_x, lighting.direction_y); }

static inline auto overlay_rim_light(const overlay_lighting lighting, const float distance) -> float {
    const float2 slope = float2(metal::dfdx(distance), metal::dfdy(distance));
    const float length = metal::length_squared(slope);
    const float2 normal = length > FLT_MIN ? slope * metal::rsqrt(length) : float2(0.0F);
    return metal::mix(lighting.ambient, 1.0F, metal::saturate(metal::dot(overlay_light_direction(lighting), normal)));
}
