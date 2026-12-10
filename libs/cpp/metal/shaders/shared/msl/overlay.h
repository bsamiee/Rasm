#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr constant float overlay_glow_sigma_extent = 3.0F;

// --- [MODELS] --------------------------------------------------------------------------

struct Overlay_quad_vertex_out {
    float4 position [[position]];
    float2 pixel;
};

struct Overlay_instance_vertex_out {
    float4 position [[position]];
    float2 pixel;
    uint instance_index [[flat]];
    float inv_pixel_scale [[flat]];
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto overlay_to_ndc(const float2 pixel, const float2 inv_size) -> float4 {
    const float2 ndc = pixel * inv_size * 2.0F - 1.0F;
    return float4(ndc.x, -ndc.y, 0.0F, 1.0F);
}

inline auto overlay_quad_uv(const uint vertex_id) -> float2 { return float2(uint2(vertex_id, vertex_id >> 1U) & 1U); }

inline auto overlay_compact_glow(const float distance, const float glow_radius) -> half {
    const float t = metal::select(0.0F, metal::saturate(1.0F - metal::max(distance, 0.0F) * (1.0F / (glow_radius * overlay_glow_sigma_extent))), glow_radius > 1e-3F);
    return half(t * t * t);
}

inline auto overlay_effective_alpha(const half alpha, const bool reduce_transparency) -> half { return metal::select(alpha, half(alpha > 0.0H), reduce_transparency); }

inline auto overlay_aa_width(const float distance, const float inv_pixel_scale) -> float { return metal::max(metal::fwidth(distance), inv_pixel_scale); }

#endif
