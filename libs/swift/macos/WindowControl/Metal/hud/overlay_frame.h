#pragma once

#include <metal_stdlib>

#include "overlays.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr constant float overlay_glow_sigma_extent = 3.0F;

// --- [MODELS] --------------------------------------------------------------------------

struct Overlay_vertex_out {
    float4 position [[position]];
    float2 pixel;
    uint instance_index [[flat]];
    float inv_pixel_scale [[flat]];
};

static_assert(sizeof(Overlay_vertex_out) == 32U, "Overlay_vertex_out layout");

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto overlay_vertex(const float2 pixel, const uint instance_index, constant overlay_viewport& viewport) -> Overlay_vertex_out {
    const float2 ndc = pixel * viewport.inv_size * 2.0F - 1.0F;
    return Overlay_vertex_out{float4(ndc.x, -ndc.y, 0.0F, 1.0F), pixel, instance_index, viewport.inv_pixel_scale};
}

static inline auto overlay_rect_vertex(const uint vertex_id, const float2 low, const float2 high, const uint instance_index, constant overlay_viewport& viewport) -> Overlay_vertex_out {
    return overlay_vertex(metal::mix(low, high, float2(uint2(vertex_id, vertex_id >> 1U) & 1U)), instance_index, viewport);
}

static inline auto overlay_compact_glow(const float distance, const float glow_radius) -> half {
    const float t = glow_radius > 1e-3F ? metal::saturate(1.0F - metal::max(distance, 0.0F) / (glow_radius * overlay_glow_sigma_extent)) : 0.0F;
    return half(t * t * t);
}

static inline auto overlay_effective_alpha(const half alpha, const bool reduce_transparency) -> half { return metal::select(alpha, half(alpha > 0.0H), reduce_transparency); }

static inline auto overlay_aa_width(const float distance, const float inv_pixel_scale) -> float { return metal::max(metal::fwidth(distance), inv_pixel_scale); }

static inline auto overlay_light_direction(const overlay_lighting lighting) -> float2 { return float2(lighting.direction_x, lighting.direction_y); }

static inline auto overlay_rim_light(const overlay_lighting lighting, const float distance) -> float {
    const float2 slope = float2(metal::dfdx(distance), metal::dfdy(distance));
    const float length = metal::length_squared(slope);
    const float2 normal = length > FLT_MIN ? slope * metal::rsqrt(length) : float2(0.0F);
    return metal::mix(lighting.ambient, 1.0F, metal::saturate(metal::abs(metal::dot(overlay_light_direction(lighting), normal))));
}
