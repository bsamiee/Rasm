#pragma once

#ifdef __METAL_VERSION__

#include "graphics/effects/finishing.h"
#include "graphics/shading/brdf.h"
#include "graphics/shading/flow.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/projections.h"
#include "graphics/shading/sampling.h"

namespace reprojection {

// --- [MODELS] --------------------------------------------------------------------------

template <typename Depth, bool Metric = false>
struct Depth_field {
    Depth texture;
    shader_depth_range range;

    auto metric() const -> bool { return Metric; }

    auto extent() const -> uint2 { return texture_extent(texture); }

    auto operator()(const float2 at) const -> float { return float4(texture.sample(shading::flow_nearest, at)).x; }

    auto covers(const float depth) const -> bool {
#pragma METAL fp math_mode(safe)
        return Metric ? surface_depth(depth) : metal::isfinite(depth) && metal::abs(depth - range.clear) > FLT_EPSILON;
    }
};

template <typename Depth, typename Camera>
struct Relight_frame {
    float3 point;
    float2 pixel;
    Depth depth;
    float shadow_bias;
    float limit;
    float facing;
    Camera camera;

    [[gnu::always_inline]] auto shadowed(const float3 direction, const float trail) const -> bool {
        const uint2 size = depth.extent();
        constexpr uint steps = 8U;
        const auto blocked = [&](const uint step) __attribute__((always_inline)) {
            const float fraction = float(step) / float(steps);
            const auto [pixel_at, projected_depth] = camera.project(size, point + direction * (trail * fraction * fraction));
            const auto behind = [&](const float sampled, const float projected) {
                const float separation = (projected - sampled) * depth.range.direction;
                return depth.covers(sampled) && separation > shadow_bias && separation < limit;
            };
            return camera.covers(projected_depth) && shading::inside_extent(pixel_at, size) && metal::length_squared(pixel_at - pixel) > (depth.metric() ? 1.5F : 1.0F)
                   && behind(depth(pixel_at), projected_depth);
        };
        return trail > 0.0F && fold(1U, steps + 1U, 1U, false, [&](const uint step, const bool) { return blocked(step); }, [](const bool hit) { return !hit; });
    }

    template <typename Reflectance>
    [[gnu::always_inline]] auto lit(const Reflectance reflectance, const shader_relight_source light) const -> float3 {
        const auto radiated = [&] {
            const float range = light.location.w;
            const bool positioned = range > 0.0F;
            const float3 offset = positioned ? light.location.xyz - point : light.location.xyz;
            const float3 direction = safe_normalize(offset);
            const float square = metal::length_squared(offset);
            const float distance = metal::sqrt(square);
            const float relative = positioned ? distance / range : 0.0F;
            const float window = metal::saturate(1.0F - relative * relative);
            const float reach = positioned ? window * window / metal::max(1.0F, square) : 1.0F;
            const float trail = positioned ? metal::min(distance, light.shadow_distance) : light.shadow_distance;
            const float3 lobe = reach > 0.0F ? reflectance(float4(direction, light.angular_radius)) : float3(0.0F);
            const float rim = metal::mix(1.0F, (1.0F - facing) * (1.0F - facing), light.rim);
            return metal::any(lobe > 0.0F) && !shadowed(direction, trail) ? reach * rim * light.radiance * lobe : float3(0.0F);
        };
        return metal::any(light.radiance > 0.0F) ? radiated() : float3(0.0F);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Depth, typename Camera, typename Record, typename Normal, typename Albedo, typename Light>
static inline auto relight(const float4 original, const Depth depth, const Camera camera, const Record record, const uint2 id, const Normal normal_at, const Albedo albedo_at, const Light light_at)
    -> float4 {
#pragma METAL fp math_mode(safe)
    const auto shaded = [&](const float2 at, const float center) {
        const uint2 size = depth.extent();
        const float limit = depth.metric() ? metal::max(depth.range.discontinuity, 0.1F * center) : depth.range.discontinuity;
        const auto neighbor = [&](const float2 step) {
            const bool inside = shading::inside_extent(at + step, size);
            const float value = inside ? depth(at + step) : center;
            const float change = inside && depth.covers(value) ? metal::abs(value - center) : INFINITY;
            return float3(value, change, inside ? change : 0.0F);
        };
        const float2 x(1.0F, 0.0F);
        const float3 west = neighbor(-x);
        const float3 east = neighbor(x);
        const float3 north = neighbor(-x.yx);
        const float3 south = neighbor(x.yx);
        const float2 jump = metal::select(float2(metal::min(west.y, east.y), metal::min(north.y, south.y)), float2(0.0F), size == 1U);
        const float nearest = metal::max(jump.x, jump.y);
        const auto illuminated = [&] {
            const float3 point = camera.point(size, at, center);
            const float3 facing_view = -depth.range.direction * camera.ray(size, at);
            const auto tangent = [&](const float2 step, const float3 before, const float3 after) {
                const bool leading = before.y < after.y;
                const float direction = leading ? -1.0F : 1.0F;
                return direction * (camera.point(size, at + direction * step, leading ? before.x : after.x) - point);
            };
            const auto derived = [&] { return metal::cross(tangent(x.yx, north, south), tangent(x, west, east)); };
            const float3 axis = safe_normalize(normal_at(derived, facing_view));
            const float3 normal = metal::length_squared(axis) > 0.0F ? axis * metal::copysign(1.0F, metal::dot(axis, facing_view)) : facing_view;
            const float3 base = metal::saturate(albedo_at());
            const float bias = depth.metric() ? metal::max(record.shadow_bias, 0.0025F * center) : record.shadow_bias;
            const Relight_frame<Depth, Camera> frame{point, at, depth, bias, limit, metal::saturate(metal::dot(normal, facing_view)), camera};
            const auto sum_lights = [&](const auto reflectance) {
                return fold(0U, record.lights, 1U, float3(0.0F), [&](const uint index, const float3 sum) { return sum + frame.lit(reflectance, light_at(index)); });
            };
            const auto surface = [&] {
                const auto lobes = shading::make_brdf_lobes(normal, shading::across(normal), facing_view,
                    {.base_color = packed_float3(base), .roughness = record.roughness, .coat_roughness = 1.0F, .film_ior = 1.0F, .substrate_ior = 1.0F});
                return sum_lights([&](const float4 light) { return shading::evaluate_brdf_lobe(lobes, light); });
            };
            const float3 illumination = depth.metric() ? sum_lights([&](const float4 light) { return shading::ggx_isotropic_lobe(normal, facing_view, base, record.roughness, light); }) : surface();
            const float discontinuity = depth.metric() ? nearest : metal::max(metal::max(west.z, east.z), metal::max(north.z, south.z));
            const float edge = 1.0F - metal::smoothstep((depth.metric() ? 0.65F : 0.5F) * limit, limit, discontinuity);
            return float4(original.rgb + edge * original.a * illumination, original.a);
        };
        return nearest < limit ? illuminated() : original;
    };
    const auto facing = [&] {
        const float2 at = shading::sample_position(id);
        const float center = depth(at);
        return depth.covers(center) ? shaded(at, center) : original;
    };
    return record.lights != 0U && original.a > 0.0F ? facing() : original;
}

}

#endif
