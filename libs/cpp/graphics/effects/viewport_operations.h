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
    metal_depth_view record;
    metal::float4x4 projection;
    float3 right;
    float3 forward;
    float3 origin;
    float near;

    static auto from(const metal_depth_view record) -> View {
        const metal::float4x4 placed = transform(record.camera.view_to_world);
        const metal::float3x3 axes(placed[0].xyz, placed[1].xyz, placed[2].xyz);
        const metal_projection_parameters lens = record.camera.lens;
        const metal_depth_coding coding = record.depth;
        const float2 jitter = float2(record.jitter) * image_to_view_axis / extent_of(lens);
        const auto clipped = [&](const float4 world) {
            const float3 seen = (world.xyz - world.w * placed[3].xyz) * axes;
            const float2 weights = metal::select(float2(world.w, -seen.z), float2(-seen.z, world.w), coding.reciprocal != 0U);
            const float2 place = (seen.xy - float2(lens.center) * weights.x) / float2(lens.size) + jitter * weights.x;
            return float4(2.0F * place, (weights.y - coding.offset * weights.x) / coding.scale, weights.x);
        };
        const metal::float4x4 projection(
            clipped(float4(1.0F, 0.0F, 0.0F, 0.0F)), clipped(float4(0.0F, 1.0F, 0.0F, 0.0F)), clipped(float4(0.0F, 0.0F, 1.0F, 0.0F)), clipped(float4(0.0F, 0.0F, 0.0F, 1.0F)));
        const float line = metal::fma(coding.scale, 1.0F - coding.empty, coding.offset);
        return {record, projection, axes[0], -axes[2], placed[3].xyz, coding.reciprocal != 0U ? 1.0F / line : line};
    }

    auto distance(const float3 point) const -> float { return metal::dot(point - origin, forward); }

    auto distance(const float4 stored) const -> float {
        const float reach = distance(stored.xyz);
        return stored.w > 0.0F && metal::isfinite(reach) ? metal::max(reach, FLT_MIN) : INFINITY;
    }

    auto pixel(const float3 point) const -> float2 { return camera_pixel(record, float4(point, 1.0F)).point; }

    auto ray(const float2 at) const -> shading::Ray_segment {
        const Ray sight = world_ray(record.camera, at - float2(record.jitter));
        return {sight.origin + sight.direction * (near / metal::dot(sight.direction, forward)), sight.direction};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto brought_forward(const float4 clip, const float bias) -> float4 { return float4(clip.xy, metal::fma(-bias, clip.w, clip.z), clip.w); }

static inline auto plane_uv(const shader_view_plane surface, const float3 point) -> float2 { return shading::plane_uv(surface.origin, surface.across, surface.up, point); }

static inline auto plane_hit(const shader_view_plane surface, const shading::Ray_segment ray) -> float { return shading::plane_hit(surface.origin, surface.across, surface.up, ray); }

}

#endif
