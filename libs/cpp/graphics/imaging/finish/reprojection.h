#pragma once

#include "../../shading/flow.h"
#include "../../shading/primitives.h"
#include "../../shading/projections.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/sampling.h"
#include "graphics/shading/surface_layers.h"
#include "graphics/shading/visibility.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { relight_most_lights = 256 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct Depth_relight {
    metal_camera_parameters camera;
    float discontinuity;
    float shadow_bias;
    float roughness;
    float prior_illumination;
    uint32_t lights PARAMETER("1", 0, relight_most_lights, "Lamps bound");
    uint32_t has_normals;
    uint32_t has_albedo;
    uint32_t reserved;
} Depth_relight;

typedef struct Camera_blur {
    float discontinuity MEANING("Meters between surfaces that hide one another");
    metal_motion_blur motion;
} Camera_blur;

typedef struct Camera_velocity {
    metal_camera_parameters current;
    metal_camera_parameters previous;
} Camera_velocity;

static_assert(sizeof(Depth_relight) == 184U && alignof(Depth_relight) == 4U);
static_assert(sizeof(Camera_blur) == 48U && alignof(Camera_blur) == 4U);
static_assert(sizeof(Camera_velocity) == 304U && alignof(Camera_velocity) == 4U);

#ifdef __METAL_VERSION__
struct Metric_camera {
    metal_projection_parameters lens;
    Window window;
    metal::float3x3 axes;
    float3 origin;

    static auto from(const metal_camera_parameters camera) -> Metric_camera {
        const metal::float4x4 world = transform(camera.view_to_world);
        return {camera.lens, window_of(camera.lens), metal::float3x3(world[0].xyz, world[1].xyz, world[2].xyz), world[3].xyz};
    }

    auto view(const float3 world) const -> float3 { return (world - origin) * axes; }

    auto point(const uint2, const float2 pixel, const float depth) const -> float3 { return axes * projection_point(lens, pixel, depth) + origin; }

    auto ray(const uint2, const float2 pixel) const -> float3 { return safe_normalize(axes * direction(lens, window, pixel)); }

    auto project(const uint2, const float3 world) const -> Projected { return projected(lens, window, view(world)); }

    auto project_direction(const float3 world) const -> float2 { return present(located(lens, window, world * axes), lens.kind != metal_projection_code_orthographic); }

    static auto covers(const float depth) -> bool { return surface_depth(depth); }
};

namespace reprojection {

template <typename Depth, bool Metric = false>
struct Depth_field {
    Depth texture;
    metal_depth_range range;

    auto metric() const -> bool { return Metric; }

    auto extent() const -> uint2 { return texture_extent(texture); }

    auto operator()(const float2 at) const -> float { return float4(texture.sample(shading::flow_nearest, at)).x; }

    auto covers(const float depth) const -> bool {
#pragma METAL fp math_mode(safe)
        return Metric ? surface_depth(depth) : metal::isfinite(depth) && metal::abs(depth - range.clear_value) > FLT_EPSILON;
    }
};

template <typename Depth, typename Camera>
struct Relight_frame {
    float3 point;
    Camera camera;
    float2 pixel;
    Depth depth;
    float shadow_bias;
    float limit;
    float facing;
    uint shadow_steps;

    [[gnu::always_inline]] auto shadowed(const float3 offset, const float trail) const -> bool {
        const uint2 size = depth.extent();
        const float3 travel = trail * safe_normalize(offset);
        const float clearance = depth.metric() ? 1.5F : 1.0F;
        const auto project = [&](const float fraction) {
            const Projected ahead = camera.project(size, point + travel * fraction);
            const bool clear = camera.covers(ahead.depth) && metal::length_squared(ahead.point - pixel) > clearance;
            return Projected{present(ahead.point, clear), ahead.depth * depth.range.direction};
        };
        const auto blocker = [&](const uint2 at) {
            const float distance = depth(shading::sample_position(at));
            return shading::Blocker{distance * depth.range.direction, float(depth.covers(distance))};
        };
        const metal_contact_parameters contact{.bias = shadow_bias, .thickness = limit, .growth = 2.0F, .steps = shadow_steps};
        return trail > 0.0F && shading::contact_occlusion(size, uint2(pixel), contact, 1.0F, project, blocker) > 0.0F;
    }

    template <typename Reflectance, typename Light>
    [[gnu::always_inline]] auto lit(const Reflectance reflectance, const Light light) const -> float3 {
        const auto radiated = [&] {
            const float range = light.location.w;
            const bool positioned = range > 0.0F;
            const float3 offset = positioned ? light.location.xyz - point : light.location.xyz;
            const auto positioned_light = [&] {
                const float square = metal::length_squared(offset);
                const float distance = metal::sqrt(square);
                const float relative = distance / range;
                const float window = metal::saturate(1.0F - relative * relative);
                return float2(window * window / metal::max(1.0F, square), metal::min(distance, light.shadow_distance));
            };
            const float2 light_path = positioned ? positioned_light() : float2(1.0F, light.shadow_distance);
            const float3 lobe = light_path.x > 0.0F ? reflectance(float4(offset, light.angular_radius)) : float3(0.0F);
            const float grazing = 1.0F - facing;
            const float rim = metal::mix(1.0F, grazing * grazing, light.rim);
            const bool lit = metal::any(lobe > 0.0F) && !shadowed(offset, light_path.y);
            return lit ? light_path.x * rim * light.radiance * lobe : float3(0.0F);
        };
        return metal::any(light.radiance > 0.0F) ? radiated() : float3(0.0F);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Depth, typename Camera, typename Record, typename Normal, typename Albedo, typename Light>
static inline auto relight(const float4 original,
    const Depth depth,
    const Camera camera,
    const Record record,
    const uint2 id,
    const Normal normal_at,
    const Albedo albedo_at,
    const Light light_at,
    const uint shadow_steps = 8U) -> float4 {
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
                const bool use_before = before.y < after.y;
                const float direction = use_before ? -1.0F : 1.0F;
                return direction * (camera.point(size, at + direction * step, use_before ? before.x : after.x) - point);
            };
            const auto derived = [&] { return metal::cross(tangent(x.yx, north, south), tangent(x, west, east)); };
            const float3 axis = safe_normalize(normal_at(derived, facing_view));
            const float3 normal = metal::length_squared(axis) > 0.0F ? (metal::dot(axis, facing_view) < 0.0F ? -axis : axis) : facing_view;
            const float3 base = metal::saturate(albedo_at());
            const float bias = depth.metric() ? metal::max(record.shadow_bias, 0.0025F * center) : record.shadow_bias;
            const Relight_frame<Depth, Camera> frame{point, camera, at, depth, bias, limit, metal::saturate(metal::dot(normal, facing_view)), shadow_steps};
            constexpr float measured_smoothness = 0.14F;
            constexpr float drawn_smoothness = 0.05F;
            const float roughness = metal::max(record.roughness, depth.metric() ? measured_smoothness : drawn_smoothness);
            const auto reflectance = shading::viewed(shading::Base{dielectric_surface(base, roughness), shading::basis(normal)}, {facing_view});
            const float3 illumination = fold(Steps<relight_most_lights>(record.lights), float3(0.0F), [&](const uint index, const float3 sum) { return sum + frame.lit(reflectance, light_at(index)); });
            const float discontinuity = depth.metric() ? nearest : metal::max(metal::max(west.z, east.z), metal::max(north.z, south.z));
            const float edge = 1.0F - metal::smoothstep((depth.metric() ? 0.65F : 0.5F) * limit, limit, discontinuity);
            return float4(original.rgb + edge * original.a * illumination, original.a);
        };
        return nearest < limit ? illuminated() : original;
    };
    const auto at_surface = [&] {
        const float2 at = shading::sample_position(id);
        const float center = depth(at);
        return depth.covers(center) ? shaded(at, center) : original;
    };
    return record.lights != 0U && original.a > 0.0F ? at_surface() : original;
}

}
#endif
