#pragma once

#include <metal_stdlib>

#include "graphics/effects/effect.h"
#include "graphics/effects/illumination.h"
#include "graphics/effects/layers/forms.h"
#include "graphics/effects/layers/regions.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/random/sequences.h"
#include "overlays.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Overlay_vertex_out {
    float4 position [[position]];
    float2 point;
    uint instance_index [[flat]];
};

struct Overlay_box {
    float2 center;
    float2 half_size;

    static auto of(const float4 bounds) -> Overlay_box { return {bounds.xy + 0.5F * bounds.zw, 0.5F * bounds.zw}; }

    auto contour(const float2 local, const float4 radii, const bool continuous) const -> Shape_contour { return Shape_contour::of(Rounded_rectangle{half_size, radii, float(continuous)}, local); }
};

struct Overlay_layers {
    float4 body;
    float coverage;
    float shadow = 0.0F;
    float4 glow = float4(0.0F);
    float4 line = float4(0.0F);
    float3 light = float3(0.0F);
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [VERTICES]

static inline auto overlay_vertex(const overlay_frame& frame, const float2 point, const uint instance_index) -> Overlay_vertex_out {
    const float2 ndc = 2.0F * point * frame.inv_size - 1.0F;
    return {float4(ndc.x, -ndc.y, 0.0F, 1.0F), point, instance_index};
}

static inline auto overlay_vertex(const overlay_frame& frame, const uint vertex_id, const float2 low, const float2 high, const uint instance_index) -> Overlay_vertex_out {
    const float bleed = 2.0F * frame.pixel;
    return overlay_vertex(frame, metal::mix(low - bleed, high + bleed, quad_corner(vertex_id)), instance_index);
}

static inline auto overlay_shadow_extent(const overlay_frame& frame) -> float { return frame.shadow_color.a > 0.0F ? overlay_shadow_reach(frame.shadow_feather) : 0.0F; }

static inline auto overlay_reach(const overlay_frame& frame, const float glow_radius) -> float { return metal::max(glow_radius * frame.glow_extent, overlay_shadow_extent(frame)); }

static inline auto overlay_corner_inset(const float radius, const float half_extent) -> float {
    return M_SQRT1_2_F * Rounded_rectangle{float2(half_extent), float4(radius), 1.0F}(half_extent, half_extent).distance;
}

// --- [LAYERS]

static inline auto overlay_opacity(const float alpha, const bool opaque) -> float { return metal::select(alpha, float(alpha > 0.0F), opaque); }

static inline auto overlay_band(const Shape_contour contour, const float pixel) -> float { return pixel * metal::length(contour.slope); }

static inline auto overlay_shadow(const overlay_frame& frame, const float distance) -> float {
    const float extent = overlay_shadow_extent(frame);
    return distance < extent ? metal::saturate(blurred_coverage(distance, frame.shadow_feather) - blurred_coverage(extent, frame.shadow_feather)) : 0.0F;
}

static inline auto overlay_glow(const overlay_frame& frame, const float distance, const float radius) -> float {
    const auto thrown = [&] {
        const float away = metal::max(distance, 0.0F) / radius;
        const float squared = away * away;
        const float end = squared / (frame.glow_extent * frame.glow_extent);
        const float window = metal::saturate(1.0F - end * end);
        return window * window / (1.0F + squared);
    };
    return radius > 0.0F && frame.glow_extent > 0.0F ? thrown() : 0.0F;
}

static inline auto overlay_glass(const device overlay_frame& frame, const Shape_contour contour, const float corner, const float pixel) -> Lit_layer {
    const auto mirrored = [&]() -> Lit_layer {
        const effect_layer_outline rim{.bezel = {frame.bezel > 0.0F ? frame.bezel : corner, 0.0F}, .rise = frame.thickness, .section = effect_layer_section_smooth};
        const Dual<2> height = beveled(rim, contour, 0.0F, layer_place(float2(0.0F), pixel));
        const float3 normal = slope_normal(height.slope);
        const Illumination illumination{frame.room, &frame.key};
        return {float4(float3(0.0F), illumination.mirrored(normal.z, frame.index)), illumination.reflected(normal, frame.index, height.slope_variance())};
    };
    return frame.thickness > 0.0F ? mirrored() : Lit_layer{float4(0.0F), float3(0.0F)};
}

static inline auto overlay_surface(const overlay_frame& frame, const Overlay_layers layers, const float progress, const float2 position) -> half4 {
    const float outside = 1.0F - layers.coverage;
    const float4 around = source_over(premultiply(float4(frame.shadow_color), layers.shadow * outside), layers.glow * outside);
    const float4 matter = source_over(source_over(around, layers.body * layers.coverage), layers.line);
    const float3 dither = (sample_sequence(uint2(position), 0U, 0U).triple(0U) - 0.5F) * (matter.a / float(UCHAR_MAX));
    return half4(metal::saturate(progress) * float4(metal::max(matter.rgb + layers.light * layers.coverage + dither, 0.0F), matter.a));
}
