#pragma once

#include "graphics/shading/camera.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "view.h"
#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/textures.h"
#else
#include <stddef.h>

#include "graphics/scheduling/plan.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) viewport_measure_role : uint32_t {
    viewport_measure_role_scene MEANING("What can hide a part, as positions or as depths, whichever the part itself is given by") = viewport_surface_roles,
    viewport_measure_role_picture MEANING("Number in red and coverage in green")
} viewport_measure_role;

typedef enum __attribute__((enum_extensibility(closed))) viewport_light_role : uint32_t {
    viewport_light_role_picture MEANING("Light in red and coverage in green") = viewport_surface_roles
} viewport_light_role;

typedef enum __attribute__((enum_extensibility(closed))) viewport_reading : uint32_t {
    viewport_reading_angle MEANING("Radians between the normal and the axis. Without a picture of normals each flat face reads its own"),
    viewport_reading_heading MEANING("Radians the normal turns about the axis from north by the right hand, missing where it lies along the axis"),
    viewport_reading_reflection MEANING("Radians between the mirrored view and the axis"),
    viewport_reading_height MEANING("Meters along the axis from the origin"),
    viewport_reading_depth MEANING("Meters from the eye along the view"),
    viewport_reading_hidden MEANING("Meters a part lies behind the scene, missing where it is seen"),
    viewport_reading_curvature MEANING("Bend of the strongest direction in one over meters, above 0 where the surface stands out. Missing where nothing of the same surface lies beside it")
} viewport_reading;

typedef struct viewport_measure {
    shading_camera_view camera;
    viewport_reading reading;
    packed_float3 axis MEANING("Unit direction an angle, a heading or a height is taken against");
    packed_float3 north MEANING("Unit direction across the axis headings start from");
    packed_float3 origin MEANING("Point heights start from");
    float tolerance PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Way a part lies behind the scene before it counts as hidden") USUAL(0.0F, 0.05F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Distance over which a surface bends, so a wide one passes over fine relief") USUAL(0.001F, 1.0F);
} viewport_measure;

typedef struct viewport_light {
    shading_camera_view camera;
    packed_float3 ground MEANING("Unit direction flat ground faces, whose light then reads 1. Zero reads the light itself, in W/m²");
    float ambient PARAMETER(parameter_unit_watt_per_square_meter, 0.0F, INFINITY, "Light that reaches every side alike");
    float aspect PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Weight a lamp keeps on a slope that runs across it. 1 lights every slope alike") USUAL(0.0F, 1.0F);
    uint32_t lamps PARAMETER(parameter_unit_one, 0U, metal_most_lamps, "Lamps bound");
} viewport_light;

#ifndef __METAL_VERSION__
typedef struct viewport_lighting {
    viewport_light light;
    const metal_light* _Nullable lamps;
} viewport_lighting;
#endif

static_assert(sizeof(viewport_measure) == 208U && alignof(viewport_measure) == 4U);
static_assert(__builtin_offsetof(viewport_measure, axis) == 164U && __builtin_offsetof(viewport_measure, tolerance) == 200U);
static_assert(sizeof(viewport_light) == 184U && alignof(viewport_light) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
#ifdef __cplusplus
extern "C" {
#endif

[[gnu::nothrow]] MEANING("Passes that read one number from each pixel of a surface, with its coverage") size_t
    viewport_measure_plan(const viewport_measure* _Nonnull measure, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Passes that read the light a surface receives from lamps, with its coverage") size_t
    viewport_light_plan(const viewport_lighting* _Nonnull lighting, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#else
namespace viewport {

// --- [DIRECTIONS]

static inline auto angle_between(const float3 direction, const float3 axis) -> float { return metal::precise::atan2(metal::length(metal::cross(direction, axis)), metal::dot(direction, axis)); }

static inline auto turn_about(const float3 direction, const float3 axis, const float3 start) -> float {
    const float2 turned(metal::dot(direction, start), metal::dot(direction, metal::cross(axis, start)));
    return present(math_tau * metal::fract(metal::precise::atan2(turned.y, turned.x) / math_tau), metal::length_squared(turned) > FLT_EPSILON);
}

// --- [CURVATURE]

[[gnu::always_inline]] static inline auto curvature(const Surfaces surfaces, const uint2 pixel, const Surface center, const thread View& view, const float reach) -> float {
    constexpr uint around = 8U;
    constexpr float least = 1e-4F;

    struct Fitted {
        float3 spread;
        float3 bent;
    };

    const metal::float3x3 frame = shading::basis(center.normal);
    const float2 here = shading::sample_position(pixel);
    const float span = metal::max(reach, view.texel(center.position));
    const Fitted sum = fold(Steps<around>(), Fitted{float3(0.0F), float3(0.0F)}, [&](const uint index, const Fitted held) {
        const float turn = float(index) * (2.0F / float(around));
        const float2 moved = view.pixel(center.position + span * (metal::cospi(turn) * frame[0] + metal::sinpi(turn) * frame[1])) - here;
        const float stretch = metal::max(1.0F / metal::length(moved), 1.0F);
        const float2 at = here + stretch * moved;
        const auto joined = [&] {
            const Surface other = surfaces.at(uint2(at), view);
            const float3 way = other.position - center.position;
            const float2 offset = (way * frame).xy;
            const float2 turned = (other.normal * frame).xy;
            const float farthest = 2.0F * stretch * span;
            const bool same = metal::all(viewport_identity_packed(other.identity) == viewport_identity_packed(center.identity)) && metal::length_squared(way) < farthest * farthest
                              && metal::dot(other.normal, center.normal) > 0.0F;
            const float weight = same ? other.coverage : 0.0F;
            return Fitted{held.spread + weight * offset.xxy * offset.xyy, held.bent + weight * float3(offset.x * turned.x, offset.y * turned.x + offset.x * turned.y, offset.y * turned.y)};
        };
        return shading::inside_extent(at, surfaces.extent()) ? joined() : held;
    });
    const float whole = sum.spread.x + sum.spread.z;
    const float2 own = sum.spread.xz + least * whole;
    const float2 single = sum.bent.xz / own;
    const float2 crossed = sum.spread.y / own;
    const float twist = (sum.bent.y - sum.spread.y * (single.x + single.y)) / ((1.0F + 2.0F * least) * whole - sum.spread.y * (crossed.x + crossed.y));
    const float2 straight = single - twist * crossed;
    const float middle = 0.5F * (straight.x + straight.y);
    return present(middle + metal::copysign(metal::length(float2(0.5F * (straight.x - straight.y), twist)), middle), whole > 0.0F);
}

// --- [LIGHT]

template <typename Records>
[[gnu::always_inline]] static inline auto received(const Records lamps, const uint count, const float3 point, const float3 normal, const float3 ground, const float aspect) -> float {
    const auto level = [&](const float3 direction) { return safe_normalize(direction - metal::dot(direction, ground) * ground); };
    const float3 downhill = level(normal);
    return fold(Steps<metal_most_lamps>(count), 0.0F, [&](const uint index, const float held) {
        const shading::Light lamp{lamps[index]};
        const float3 heading = level(float3(lamp.held.center) - float(!lamp.distant()) * point);
        const bool directed = metal::any(ground != 0.0F) && metal::any(downhill != 0.0F) && metal::any(heading != 0.0F);
        const float weight = directed ? metal::mix(aspect, 1.0F, metal::abs(metal::dot(downhill, heading))) : 1.0F;
        return held + weight * luminance(lamp.irradiance(point, normal));
    });
}

}
#endif
