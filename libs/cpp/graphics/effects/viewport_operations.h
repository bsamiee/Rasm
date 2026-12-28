#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "graphics/shading/geometry.h"
#include "graphics/shading/projections.h"
#include "graphics/shading/sampling.h"
#include "viewport.h"

namespace viewport {

// --- [TYPES] ---------------------------------------------------------------------------

struct Mip_grid {
    uint2 base;
    uint level;

    auto extent() const -> uint2 { return metal::max(uint2(1U), base >> level); }

    auto cell(const uint2 at) const -> uint2 { return metal::min(at >> level, extent() - 1U); }

    auto bounds(const uint2 at) const -> uint4 {
        const uint2 end = at + 1U;
        return uint4(at << level, metal::select(end << level, base, end == extent()));
    }
};

struct View {
    metal::float4x4 projection;
    metal::float3x3 screen;
    float3 right;
    float3 forward;
    float3 origin;
    float2 extent;
    float near;
    float spread;

    [[gnu::always_inline]] static auto from(const metal_depth_view record) -> View {
        const metal::float4x4 placed = transform(record.camera.view_to_world);
        const metal::float3x3 axes(placed[0].xyz, placed[1].xyz, placed[2].xyz);
        const metal_projection_parameters lens = record.camera.lens;
        const metal_depth_coding coding = record.depth;
        const bool perspective = coding.reciprocal != 0U;
        const float2 extent = extent_of(lens);
        const float2 step = image_to_view_axis * float2(lens.size) / extent;
        const float2 corner = float2(lens.center) - (0.5F * extent + float2(record.jitter)) * step;
        const auto clipped = [&](const float4 world) {
            const float3 seen = (world.xyz - world.w * placed[3].xyz) * axes;
            const float2 weights = metal::select(float2(world.w, -seen.z), float2(-seen.z, world.w), perspective);
            const float2 pixel = (seen.xy - corner * weights.x) / step;
            return float4(image_to_view_axis * (2.0F * pixel / extent - weights.x), (weights.y - coding.offset * weights.x) / coding.scale, weights.x);
        };
        const metal::float4x4 projection(
            clipped(float4(1.0F, 0.0F, 0.0F, 0.0F)), clipped(float4(0.0F, 1.0F, 0.0F, 0.0F)), clipped(float4(0.0F, 0.0F, 1.0F, 0.0F)), clipped(float4(0.0F, 0.0F, 0.0F, 1.0F)));
        const metal::float3x3 screen(axes[0] * step.x, axes[1] * step.y, axes[0] * corner.x + axes[1] * corner.y);
        const float line = metal::fma(coding.scale, 1.0F - coding.empty, coding.offset);
        return {projection, screen, axes[0], -axes[2], placed[3].xyz, extent, perspective ? 1.0F / line : line, float(perspective)};
    }

    auto distance(const float3 point) const thread -> float { return metal::dot(point - origin, forward); }

    auto distance(const float4 stored) const thread -> float {
        const float reach = distance(stored.xyz);
        return stored.w > 0.0F && metal::isfinite(reach) ? metal::max(reach, FLT_MIN) : INFINITY;
    }

    auto pixel(const float3 point) const thread -> float2 {
        const float4 clip = projection * float4(point, 1.0F);
        return present(shading::ndc_to_pixel(clip.xy / clip.w, extent), distance(point) > 0.0F);
    }

    auto ray(const float2 at) const thread -> shading::Ray_segment {
        const float3 aside = screen * float3(at, 1.0F);
        return {origin + aside * metal::mix(1.0F, near, spread) + forward * near, metal::normalize(forward + aside * spread)};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto depth_delta(const metal_depth_coding coding, const float delta) -> float { return coding.empty == 0.0F ? -delta : delta; }

static inline auto brought_forward(const float4 clip, const metal_depth_coding coding, const float bias) -> float4 { return float4(clip.xy, metal::fma(-depth_delta(coding, bias), clip.w, clip.z), clip.w); }

[[gnu::always_inline]] static inline auto camera_pixel(const View view, const float4 world) -> Projected { return {view.pixel(world.xyz / world.w), view.distance(world.xyz / world.w)}; }

[[gnu::always_inline]] static inline auto world_point(const View view, const float2 pixel, const float depth) -> float3 {
    return view.origin + view.screen * float3(pixel, 1.0F) * metal::mix(1.0F, depth, view.spread) + view.forward * depth;
}

static inline auto plane_uv(const shader_view_plane surface, const float3 point) -> float2 { return shading::plane_uv(surface.origin, surface.across, surface.up, point); }

static inline auto plane_hit(const shader_view_plane surface, const shading::Ray_segment ray) -> float { return shading::plane_hit(surface.origin, surface.across, surface.up, ray); }

}

#endif
