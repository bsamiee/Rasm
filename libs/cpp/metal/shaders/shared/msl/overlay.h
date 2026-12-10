#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "metal/shaders/shared/msl/blend.h"
#include "metal/shaders/shared/msl/math.h"
#include "overlay_shader_types.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr constant float overlay_glow_sigma_extent = 3.0F;

// --- [MODELS] --------------------------------------------------------------------------

struct Overlay_quad_vertex_out {
    float4 position [[position]];
    float2 pixel;
    float2 uv;
};

struct Overlay_instance_vertex_out {
    float4 position [[position]];
    float2 pixel;
    uint instance_index [[flat]];
    float inv_pixel_scale [[flat]];
};

static_assert(sizeof(Overlay_quad_vertex_out) == 32U, "Overlay_quad_vertex_out size");
static_assert(sizeof(Overlay_instance_vertex_out) == 32U, "Overlay_instance_vertex_out size");

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto overlay_to_ndc(const float2 pixel, const float2 inv_size) -> float4 {
    const float2 ndc = pixel * inv_size * 2.0F - 1.0F;
    return float4(ndc.x, -ndc.y, 0.0F, 1.0F);
}

inline auto overlay_quad_uv(const uint vertex_id) -> float2 { return float2((vertex_id & 1U) != 0U ? 1.0F : 0.0F, (vertex_id & 2U) != 0U ? 1.0F : 0.0F); }

inline auto overlay_hollow_frame_point(const uint vertex_id, const float2 center, const float2 outer_half, const float2 inner_half) -> float2 {
    const uint corner = (vertex_id >> 1U) & 3U;
    const float2 sign = float2(((corner ^ (corner >> 1U)) & 1U) != 0U ? 1.0F : -1.0F, (corner & 2U) != 0U ? 1.0F : -1.0F);
    const float2 extent = (vertex_id & 1U) == 0U ? outer_half : inner_half;
    return center + sign * extent;
}

inline auto overlay_annular_point(const uint vertex_id, const float2 center, const float inner_radius, const float outer_radius, const uint segment_count) -> float2 {
    const uint count = metal::max(segment_count, 3U);
    const uint raw_segment = vertex_id >> 1U;
    const uint segment = metal::select(raw_segment % count, raw_segment, raw_segment < count);
    const float half_turns = 2.0F * (float(segment) / float(count));
    const float2 radial_dir = float2(metal::sinpi(half_turns), -metal::cospi(half_turns));
    const float circumscribed_outer = outer_radius / metal::cos(math_pi / float(count));
    const float radius = (vertex_id & 1U) == 0U ? circumscribed_outer : inner_radius;
    return center + radial_dir * radius;
}

inline auto overlay_compact_glow(const float distance, const float glow_radius) -> half {
    const bool enabled = glow_radius > 1e-3F;
    const float inv_extent = metal::select(0.0F, 1.0F / (glow_radius * overlay_glow_sigma_extent), enabled);
    const float t = metal::saturate(1.0F - metal::max(distance, 0.0F) * inv_extent);
    return half(metal::select(0.0F, t * t * t, enabled));
}

inline auto overlay_effective_alpha(const half alpha, const bool reduce_transparency) -> half { return metal::select(alpha, half(alpha > 0.0H), reduce_transparency); }

inline auto overlay_aa_width(const float distance, const float inv_pixel_scale) -> float { return metal::max(metal::fwidth(distance), inv_pixel_scale); }

#endif
