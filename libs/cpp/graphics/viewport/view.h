#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"

#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "graphics/shading/camera.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/textures.h"
#include "graphics/shading/visibility.h"
#else
#include <stdint.h>
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t {
    viewport_surface_roles MEANING("Roles every operation on a surface starts with, those of viewport_surface_role. Its kernels bind them in that order after the pictures they write, and their own "
                                   "after them. Their camera has a rectilinear or parallel lens without distortion, and a plan refuses any other. Terrain takes every lens") = 4U,
    viewport_section_most_planes = 8U,
    viewport_every_surface MEANING("In place of a material or a cut, for surfaces of each") = 0xFFFFFFFFU
};

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) viewport_surface_role : uint32_t {
    viewport_surface_role_positions MEANING("Point each pixel sees in meters, its coverage in alpha"),
    viewport_surface_role_normals MEANING("Unit directions in the world. Left out, each flat face gives its own"),
    viewport_surface_role_identities MEANING("Object, material and cut, as viewport_identity_packed holds them"),
    viewport_surface_role_depths MEANING("Depths as the camera codes them, read where no positions are bound")
} viewport_surface_role;

typedef struct viewport_plane {
    packed_float3 origin;
    packed_float3 across MEANING("Unit direction to the right on the plane");
    packed_float3 up MEANING("Unit direction up the plane, square to the one across");

#ifdef __METAL_VERSION__
    auto normal() const -> float3 { return metal::cross(float3(across), float3(up)); }

    auto place(const float3 point) const -> float2 { return graphics::shading::plane_uv(float3(origin), float3(across), float3(up), point); }

    auto hit(const Ray ray) const -> float { return graphics::shading::plane_hit(float3(origin), float3(across), float3(up), ray); }

    auto beyond(const float3 point) const -> float { return metal::dot(normal(), point - float3(origin)); }
#endif
} viewport_plane;

typedef struct viewport_cut {
    viewport_plane planes MEANING("Planes whose normal points to the side taken away")[viewport_section_most_planes];
    uint32_t count PARAMETER(parameter_unit_one, 0U, viewport_section_most_planes, "Planes used, 0 to take nothing away");
    uint32_t notched MEANING("1 takes away only what lies beyond every plane, as a cutaway does. 0 takes away what lies beyond any of them, as a section box does");
} viewport_cut;

typedef struct viewport_identity {
    uint32_t object MEANING("Number the caller gives an object, or a part it wants told apart");
    uint32_t material PARAMETER(parameter_unit_one, 0U, 0xFFFFFFFU, "Number the caller gives a material");
    uint32_t cut PARAMETER(parameter_unit_one, 0U, 15U, "Cutting plane that opened this surface, counted from 1. 0 for a surface of the model");
} viewport_identity;

static_assert(sizeof(viewport_plane) == 36U && alignof(viewport_plane) == 4U);
static_assert(sizeof(viewport_cut) == 296U && alignof(viewport_cut) == 4U && __builtin_offsetof(viewport_cut, count) == 288U);
static_assert(sizeof(viewport_identity) == 12U && alignof(viewport_identity) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("Two channels of an integer picture that hold an identity") static inline simd_uint2 viewport_identity_packed(const viewport_identity identity) {
    const simd_uint2 packed = {identity.object, (identity.cut << 28U) | (identity.material & 0xFFFFFFFU)};
    return packed;
}

static inline viewport_identity viewport_identity_unpacked(const simd_uint2 packed) {
    const viewport_identity identity = {packed.x, packed.y & 0xFFFFFFFU, packed.y >> 28U};
    return identity;
}

#ifdef __METAL_VERSION__

namespace graphics::viewport {

// --- [TYPES] ---------------------------------------------------------------------------

struct Surface {
    float3 position;
    float3 normal;
    float3 eye;
    float coverage;
    viewport_identity identity;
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
    shading_camera_depth depth;

    template <typename Camera>
    [[gnu::always_inline]] static auto from(const Camera& record) -> View {
        return by_reference([&]() __attribute__((always_inline)) -> View {
            const metal::float4x4 placed = transform(record.camera.view_to_world);
            const metal::float3x3 axes(placed[0].xyz, placed[1].xyz, placed[2].xyz);
            const shading_camera_lens lens = record.camera.lens;
            const shading_camera_depth coding = record.depth;
            const bool perspective = lens.kind != shading_camera_projection_orthographic;
            const float2 coded = perspective == (coding.reciprocal != 0U) ? float2(coding.scale, coding.offset) : float2(1.0F, 0.0F);
            const float2 dimensions = extent_of(lens);
            const float2 step = image_to_view_axis * float2(lens.size) / dimensions;
            const float2 corner = float2(lens.center) - (0.5F * dimensions + float2(record.jitter)) * step;
            const auto clipped = [&](const float4 world) {
                const float3 seen = (world.xyz - world.w * placed[3].xyz) * axes;
                const float2 weights = metal::select(float2(world.w, -seen.z), float2(-seen.z, world.w), perspective);
                const float2 pixel = (seen.xy - corner * weights.x) / step;
                return float4(image_to_view_axis * (2.0F * pixel / dimensions - weights.x), (weights.y - coded.y * weights.x) / coded.x, weights.x);
            };
            const metal::float4x4 to_clip(
                clipped(float4(1.0F, 0.0F, 0.0F, 0.0F)), clipped(float4(0.0F, 1.0F, 0.0F, 0.0F)), clipped(float4(0.0F, 0.0F, 1.0F, 0.0F)), clipped(float4(0.0F, 0.0F, 0.0F, 1.0F)));
            const metal::float3x3 rays(axes[0] * step.x, axes[1] * step.y, axes[0] * corner.x + axes[1] * corner.y);
            const float opposite = coding.offset + coding.scale;
            const float nearest = coding.reciprocal != 0U ? 1.0F / metal::max(coding.offset, opposite) : metal::min(coding.offset, opposite);
            return {to_clip, rays, axes[0], -axes[2], placed[3].xyz, dimensions, nearest, float(perspective), coding};
        });
    }

    auto distance(const float3 point) const -> float { return metal::dot(point - origin, forward); }

    auto distance(const float4 stored) const -> float {
        const float reach = distance(stored.xyz);
        return stored.w > 0.0F && metal::isfinite(reach) ? metal::max(reach, FLT_MIN) : INFINITY;
    }

    auto pixels(const float points, const float pixel) const -> int { return int(metal::clamp(metal::rint(points / pixel), 1.0F, extent.x + extent.y)); }

    auto texel(const float3 point) const -> float { return metal::length(screen[0]) * metal::mix(1.0F, distance(point), spread); }

    auto pixel(const float3 point) const -> float2 {
        const float4 clip = projection * float4(point, 1.0F);
        return present(graphics::shading::ndc_to_pixel(clip.xy / clip.w, extent), distance(point) > 0.0F);
    }

    auto ray(const float2 at) const -> Ray {
        const float3 aside = screen * float3(at, 1.0F);
        return {origin + aside * metal::mix(1.0F, near, spread) + forward * near, metal::normalize(forward + aside * spread)};
    }

    auto toward_eye(const float3 point) const -> float3 { return safe_normalize(metal::mix(-forward, origin - point, spread)); }

    auto steps(const Surface surface) const -> metal::float2x3 {
        constexpr float grazing = 1e-4F;
        const float3 lean = surface.normal / metal::max(metal::dot(surface.normal, surface.eye), grazing);
        const float scale = metal::mix(1.0F, distance(surface.position), spread);
        const auto step = [&](const float3 side) { return scale * (side - metal::dot(lean, side) * surface.eye); };
        return metal::float2x3(step(screen[0]), step(screen[1]));
    }
};

template <typename Sight>
struct Surfaces {
    Sight view;
    metal::texture2d<float, metal::access::read> positions;
    metal::texture2d<float, metal::access::read> normals;
    metal::texture2d<uint, metal::access::read> identities;
    metal::texture2d<float, metal::access::read> depths;

    auto extent() const thread -> uint2 { return texture_extent(metal::is_null_texture(positions) ? depths : positions); }

    auto holds(const int2 at) const thread -> bool {
        const bool bare = metal::is_null_texture(positions) && metal::is_null_texture(depths);
        return !bare && metal::all(at >= 0) && metal::all(uint2(at) < extent());
    }

    auto named(const uint2 at) const thread -> uint2 { return read_or(identities, at, uint4(0U)).xy; }

    auto place(const int2 at) const thread -> float4 {
        const auto rebuilt = [&] {
            const float meters = view.depth(depths.read(uint2(at)).r);
            return metal::isfinite(meters) ? float4(world_point(view, graphics::shading::sample_position(uint2(at)), meters), 1.0F) : float4(0.0F);
        };
        return !holds(at) ? float4(0.0F) : metal::is_null_texture(positions) ? rebuilt() : positions.read(uint2(at));
    }

    auto places() const thread {
        return [&](const int2 at) { return place(at); };
    }

    auto distance(const int2 at) const thread -> float {
        return !holds(at) ? INFINITY : metal::is_null_texture(positions) ? view.depth(depths.read(uint2(at)).r) : view.distance(positions.read(uint2(at)));
    }

    auto facing(const uint2 pixel, const float3 center, const float3 eye) const thread -> float3 {
        const uint2 name = named(pixel);
        const float3 stored = sampled_normal(normals, pixel);
        const auto faced = [&] {
            const auto beside = [&](const int2 at) {
                const float4 found = place(at);
                return found.w > 0.0F && metal::all(named(uint2(at)) == name) ? found : float4(0.0F);
            };
            const auto step = [&](const int2 way) { return safe_normalize(graphics::shading::surface_delta(beside, pixel, center, way)); };
            const float3 across = step(int2(1, 0));
            const float3 down = step(int2(0, 1));
            const float3 crossed = safe_normalize(metal::cross(down, across), 1e-6F);
            const float3 along = metal::any(across != 0.0F) ? across : down;
            const float3 normal = metal::any(crossed != 0.0F) ? crossed : safe_normalize(eye - metal::dot(eye, along) * along);
            return metal::faceforward(-normal, eye, normal);
        };
        const float3 face = metal::dot(stored, eye) > 0.0F ? stored : faced();
        return metal::all(stored == 0.0F) ? face : metal::faceforward(-stored, face, stored);
    }

    auto at(const uint2 pixel) const thread -> Surface {
        const float4 center = place(int2(pixel));
        const float3 eye = -world_ray(view, graphics::shading::sample_position(pixel)).direction;
        return {center.xyz, facing(pixel, center.xyz, eye), eye, graphics::shading::covered(center) ? metal::saturate(center.w) : 0.0F, viewport_identity_unpacked(named(pixel))};
    }
};

struct Surface_textures {
    metal::texture2d<float, metal::access::read> positions [[texture(1)]];
    metal::texture2d<float, metal::access::read> normals [[texture(2)]];
    metal::texture2d<uint, metal::access::read> identities [[texture(3)]];
    metal::texture2d<float, metal::access::read> depths [[texture(4)]];

    template <typename Camera>
    [[gnu::always_inline]] auto surfaces(const Camera& camera) const -> Surfaces<View> {
        return {View::from(camera), positions, normals, identities, depths};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto kept(constant viewport_cut& cut, const float3 point, const float tolerance = 0.0F) -> bool {
    const Steps<viewport_section_most_planes> planes(cut.count);
    const uint passed = fold(planes, 0U, [&](const uint index, const uint held) { return held + uint(viewport_plane(cut.planes[index]).beyond(point) > -tolerance); });
    return planes.count == 0U || passed < (cut.notched != 0U ? planes.count : 1U);
}

template <typename Mark>
static inline auto facing_planes(const float3 normal, const float sharpness, const Mark& mark) -> float4 {
    constexpr float least = 1e-3F;
    const float3 facing = metal::abs(normal);
    const float peak = metal::max3(facing.x, facing.y, facing.z);
    const auto blended = [&] {
        const float3 weight = metal::max(metal::select(float3(0.0F), metal::powr(metal::max(facing / peak, FLT_MIN), float3(sharpness)), facing > 0.0F) - least, 0.0F);
        const auto at = [&](const uint axis) { return weight[axis] > 0.0F ? mark(axis) * weight[axis] : float4(0.0F); };
        return (at(0U) + at(1U) + at(2U)) / metal::dot(weight, float3(1.0F));
    };
    return sharpness > 0.0F && peak > FLT_MIN ? blended() : mark(facing.x == peak ? 0U : facing.y == peak ? 1U : 2U);
}

static inline auto world_ray(const View& view, const float2 pixel) -> Ray { return view.ray(pixel); }

static inline auto camera_pixel(const View& view, const float4 world) -> Projected { return {view.pixel(world.xyz / world.w), view.distance(world.xyz / world.w)}; }

static inline auto world_point(const View& view, const float2 pixel, const float depth) -> float3 {
    return view.origin + view.screen * float3(pixel, 1.0F) * metal::mix(1.0F, depth, view.spread) + view.forward * depth;
}

}

#endif
