#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "graphics/shading/numerics/iteration.h"
#endif

#include "graphics/shading/camera.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/textures.h"
#include "graphics/shading/visibility.h"

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t {
    viewport_surface_roles MEANING("Roles every operation on a surface starts with, those of viewport_surface_role. Its kernels bind them in that order after the pictures they write, and their own "
                                   "after them. Their camera has a rectilinear or parallel lens without distortion, and a plan refuses any other. Terrain takes every lens") = 4U,
    viewport_section_most_planes = 8U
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

    auto place(const float3 point) const -> float2 { return shading::plane_uv(float3(origin), float3(across), float3(up), point); }

    auto hit(const Ray ray) const -> float { return shading::plane_hit(float3(origin), float3(across), float3(up), ray); }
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
namespace viewport {

static inline auto kept(constant viewport_cut& cut, const float3 point) -> bool {
    const Steps<viewport_section_most_planes> planes(cut.count);
    const uint passed = fold(planes, 0U, [&](const uint index, const uint held) {
        const viewport_plane plane = cut.planes[index];
        return held + uint(metal::dot(plane.normal(), point - float3(plane.origin)) > 0.0F);
    });
    return planes.count == 0U || passed < (cut.notched != 0U ? planes.count : 1U);
}

// --- [CAMERA]

struct View {
    metal::float4x4 projection;
    metal::float3x3 screen;
    float3 right;
    float3 forward;
    float3 origin;
    float2 extent;
    float near;
    float spread;

    [[gnu::always_inline]] static auto from(const shading_camera_view record) -> View {
        const metal::float4x4 placed = transform(record.camera.view_to_world);
        const metal::float3x3 axes(placed[0].xyz, placed[1].xyz, placed[2].xyz);
        const shading_camera_lens lens = record.camera.lens;
        const shading_camera_depth coding = record.depth;
        const bool perspective = lens.kind != shading_camera_projection_orthographic;
        const float2 coded = perspective == (coding.reciprocal != 0U) ? float2(coding.scale, coding.offset) : float2(1.0F, 0.0F);
        const float2 extent = extent_of(lens);
        const float2 step = image_to_view_axis * float2(lens.size) / extent;
        const float2 corner = float2(lens.center) - (0.5F * extent + float2(record.jitter)) * step;
        const auto clipped = [&](const float4 world) {
            const float3 seen = (world.xyz - world.w * placed[3].xyz) * axes;
            const float2 weights = metal::select(float2(world.w, -seen.z), float2(-seen.z, world.w), perspective);
            const float2 pixel = (seen.xy - corner * weights.x) / step;
            return float4(image_to_view_axis * (2.0F * pixel / extent - weights.x), (weights.y - coded.y * weights.x) / coded.x, weights.x);
        };
        const metal::float4x4 projection(
            clipped(float4(1.0F, 0.0F, 0.0F, 0.0F)), clipped(float4(0.0F, 1.0F, 0.0F, 0.0F)), clipped(float4(0.0F, 0.0F, 1.0F, 0.0F)), clipped(float4(0.0F, 0.0F, 0.0F, 1.0F)));
        const metal::float3x3 screen(axes[0] * step.x, axes[1] * step.y, axes[0] * corner.x + axes[1] * corner.y);
        const float opposite = coding.offset + coding.scale;
        const float nearest = coding.reciprocal != 0U ? 1.0F / metal::max(coding.offset, opposite) : metal::min(coding.offset, opposite);
        return {projection, screen, axes[0], -axes[2], placed[3].xyz, extent, nearest, float(perspective)};
    }

    auto distance(const float3 point) const thread -> float { return metal::dot(point - origin, forward); }

    auto distance(const float4 stored) const thread -> float {
        const float reach = distance(stored.xyz);
        return stored.w > 0.0F && metal::isfinite(reach) ? metal::max(reach, FLT_MIN) : INFINITY;
    }

    auto pixels(const float points, const float pixel) const thread -> int { return int(metal::clamp(metal::rint(points / pixel), 1.0F, extent.x + extent.y)); }

    auto texel(const float3 point) const thread -> float { return metal::length(screen[0]) * metal::mix(1.0F, distance(point), spread); }

    auto pixel(const float3 point) const thread -> float2 {
        const float4 clip = projection * float4(point, 1.0F);
        return present(shading::ndc_to_pixel(clip.xy / clip.w, extent), distance(point) > 0.0F);
    }

    auto ray(const float2 at) const thread -> Ray {
        const float3 aside = screen * float3(at, 1.0F);
        return {origin + aside * metal::mix(1.0F, near, spread) + forward * near, metal::normalize(forward + aside * spread)};
    }
};

[[gnu::always_inline]] static inline auto camera_pixel(const View view, const float4 world) -> Projected { return {view.pixel(world.xyz / world.w), view.distance(world.xyz / world.w)}; }

[[gnu::always_inline]] static inline auto world_point(const View view, const float2 pixel, const float depth) -> float3 {
    return view.origin + view.screen * float3(pixel, 1.0F) * metal::mix(1.0F, depth, view.spread) + view.forward * depth;
}

// --- [SURFACES]

struct Surface {
    float3 position;
    float3 normal;
    float3 across;
    float3 down;
    float3 eye;
    float coverage;
    viewport_identity identity;

    [[gnu::always_inline]] static auto on(const thread View& view, const float2 at, const float4 place, const float3 normal, const viewport_identity identity) -> Surface {
        constexpr float grazing = 1e-4F;
        const float3 sight = view.ray(at).direction;
        const float3 lean = normal / metal::min(metal::dot(normal, sight), -grazing);
        const float scale = metal::mix(1.0F, view.distance(place.xyz), view.spread);
        const auto step = [&](const float3 side) { return scale * (side - metal::dot(lean, side) * sight); };
        return {place.xyz, normal, step(view.screen[0]), step(view.screen[1]), -sight, shading::covered(place) ? metal::saturate(place.w) : 0.0F, identity};
    }
};

struct Surfaces {
    metal::texture2d<float, metal::access::read> positions;
    metal::texture2d<float, metal::access::read> normals;
    metal::texture2d<uint, metal::access::read> identities;
    metal::texture2d<float, metal::access::read> depths = {};
    shading_camera_depth coding = {};

    auto extent() const thread -> uint2 { return texture_extent(metal::is_null_texture(positions) ? depths : positions); }

    template <typename Sight>
    [[gnu::always_inline]] auto placed(const thread Sight& view) const thread {
        return [&view, positions = positions, depths = depths, coding = coding, last = int2(extent()) - 1](const int2 at) __attribute__((always_inline)) {
            const auto rebuilt = [&] {
                const float meters = coding(depths.read(uint2(at)).r);
                return metal::isfinite(meters) ? float4(world_point(view, shading::sample_position(uint2(at)), meters), 1.0F) : float4(0.0F);
            };
            const auto held = [&] { return metal::is_null_texture(positions) ? rebuilt() : positions.read(uint2(at)); };
            return metal::all(at >= 0 && at <= last) ? held() : float4(0.0F);
        };
    }

    auto named(const uint2 at) const thread -> uint2 { return read_or(identities, at, uint4(0U)).xy; }

    template <typename Place>
    [[gnu::always_inline]] auto facing(const Place place, const uint2 pixel, const float3 center, const float3 eye) const thread -> float3 {
        const uint2 name = named(pixel);
        const float3 stored = sampled_normal(normals, pixel);
        const auto faced = [&] {
            const auto beside = [&](const int2 at) {
                const float4 found = place(at);
                return found.w > 0.0F && metal::all(named(uint2(at)) == name) ? found : float4(0.0F);
            };
            const auto step = [&](const int2 way) { return safe_normalize(shading::surface_delta(beside, pixel, center, way)); };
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

    [[gnu::always_inline]] auto at(const uint2 pixel, const thread View& view) const thread -> Surface {
        const auto place = placed(view);
        const float2 here = shading::sample_position(pixel);
        const float4 center = place(int2(pixel));
        return Surface::on(view, here, center, facing(place, pixel, center.xyz, -view.ray(here).direction), viewport_identity_unpacked(named(pixel)));
    }

    [[gnu::always_inline]] auto at(const uint2 pixel, const thread shading_camera_view& view) const thread -> Surface {
        const auto place = placed(view);
        const float4 center = place(int2(pixel));
        const float3 eye = -world_ray(view, shading::sample_position(pixel)).direction;
        const float coverage = shading::covered(center) ? metal::saturate(center.w) : 0.0F;
        return {center.xyz, facing(place, pixel, center.xyz, eye), float3(0.0F), float3(0.0F), eye, coverage, viewport_identity_unpacked(named(pixel))};
    }
};

struct Surface_textures {
    metal::texture2d<float, metal::access::read> positions [[texture(1)]];
    metal::texture2d<float, metal::access::read> normals [[texture(2)]];
    metal::texture2d<uint, metal::access::read> identities [[texture(3)]];
    metal::texture2d<float, metal::access::read> depths [[texture(4)]];

    auto surfaces(const shading_camera_view camera) const -> Surfaces { return {positions, normals, identities, depths, camera.depth}; }
};

}
#endif
