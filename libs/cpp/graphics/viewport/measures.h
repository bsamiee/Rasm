#pragma once

#include "graphics/shading/camera.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/geometry.h"
#include "view.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum viewport_reading : uint32_t {
    viewport_reading_angle MEANING("Radians between the surface normal and the axis"),
    viewport_reading_heading MEANING("Radians the normal turns about the axis from north by the right hand, missing where it lies along the axis"),
    viewport_reading_reflection MEANING("Radians between the mirrored view and the axis"),
    viewport_reading_height MEANING("Meters along the axis from the origin"),
    viewport_reading_depth MEANING("Meters from the eye along the view"),
    viewport_reading_hidden MEANING("Meters a part lies behind the scene, missing where it is seen"),
    viewport_reading_curvature MEANING("Bend of the strongest direction in one over meters, above 0 where the surface stands out")
} viewport_reading;

typedef struct viewport_measure {
    metal_depth_view camera;
    viewport_reading reading;
    packed_float3 axis MEANING("Unit direction an angle, a heading or a height is taken against");
    packed_float3 north MEANING("Unit direction across the axis headings start from");
    packed_float3 origin MEANING("Point heights start from");
    float tolerance PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Share of its distance a part lies behind the scene before it counts as hidden") USUAL(0.0F, 0.05F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Distance over which a surface bends, so a wide one passes over fine relief") USUAL(0.001F, 1.0F);
    uint32_t faceted PARAMETER(parameter_unit_one, 0U, 1U, "1 reads each flat face in place of the normal drawn on it");
} viewport_measure;

typedef struct viewport_light {
    metal_depth_view camera;
    packed_float3 ground MEANING("Unit direction flat ground faces, whose light then reads 1. Zero reads the light itself, in W/m²");
    float ambient PARAMETER(parameter_unit_watt_per_square_meter, 0.0F, INFINITY, "Light that reaches every side alike");
    float aspect PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Weight a lamp keeps on a slope that runs across it. 1 lights every slope alike") USUAL(0.0F, 1.0F);
    uint32_t lamps PARAMETER(parameter_unit_one, 0U, metal_most_lamps, "Lamps bound");
} viewport_light;

static_assert(sizeof(viewport_measure) == 228U && alignof(viewport_measure) == 4U);
static_assert(__builtin_offsetof(viewport_measure, axis) == 180U && __builtin_offsetof(viewport_measure, tolerance) == 216U);
static_assert(sizeof(viewport_light) == 200U && alignof(viewport_light) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
namespace viewport {

// --- [DIRECTIONS]

static inline auto angle_between(const float3 direction, const float3 axis) -> float { return metal::precise::atan2(metal::length(metal::cross(direction, axis)), metal::dot(direction, axis)); }

static inline auto turn_about(const float3 direction, const float3 axis, const float3 start) -> float {
    const float2 turned(metal::dot(direction, start), metal::dot(direction, metal::cross(axis, start)));
    return present(math_tau * metal::fract(metal::precise::atan2(turned.y, turned.x) / math_tau), metal::length_squared(turned) > FLT_EPSILON);
}

static inline auto face_normal(const float3 across, const float3 down, const float3 drawn) -> float3 {
    const float3 face = safe_normalize(metal::cross(safe_normalize(down), safe_normalize(across)));
    return metal::any(face != 0.0F) ? metal::copysign(1.0F, metal::dot(face, drawn)) * face : drawn;
}

// --- [CURVATURE]

[[gnu::always_inline]] static inline auto curvature(const Surfaces surfaces, const uint2 pixel, const Surface center, const View view, const float reach) -> float {
    constexpr float widest = 64.0F;
    constexpr uint around = 8U;

    struct Fitted {
        float3 spread;
        float3 bent;
    };

    const metal::float3x3 frame = shading::basis(center.normal);
    const float texel = metal::max(metal::max(metal::length(center.across), metal::length(center.down)), FLT_MIN);
    const float stride = metal::clamp(reach / texel, 1.0F, widest);
    const int2 last = int2(texture_extent(surfaces.positions)) - 1;
    const Fitted sum = fold(Steps<around>(), Fitted{float3(0.0F), float3(0.0F)}, [&](const uint index, const Fitted held) {
        const float turn = float(index) * (2.0F / float(around));
        const int2 at = int2(pixel) + int2(metal::round(stride * float2(metal::cospi(turn), metal::sinpi(turn))));
        const auto joined = [&] {
            const Surface other = surfaces.at(uint2(at), view);
            const float3 way = other.position - center.position;
            const float3 bend = other.normal - center.normal;
            const float2 offset(metal::dot(way, frame[0]), metal::dot(way, frame[1]));
            const float2 turned(metal::dot(bend, frame[0]), metal::dot(bend, frame[1]));
            const bool same = metal::length_squared(way) < 4.0F * stride * stride * texel * texel && metal::dot(other.normal, center.normal) > 0.0F;
            const float weight = same ? other.coverage : 0.0F;
            return Fitted{held.spread + weight * offset.xxy * offset.xyy, held.bent + weight * float3(offset.x * turned.x, offset.y * turned.x + offset.x * turned.y, offset.y * turned.y)};
        };
        return metal::all(at >= 0 && at <= last) ? joined() : held;
    });
    const float2 single = safe_div(sum.bent.xz, sum.spread.xz);
    const float2 crossed = safe_div(float2(sum.spread.y), sum.spread.xz);
    const float twist = safe_div(sum.bent.y - sum.spread.y * (single.x + single.y), sum.spread.x + sum.spread.z - sum.spread.y * (crossed.x + crossed.y));
    const float2 straight = single - twist * crossed;
    const float middle = 0.5F * (straight.x + straight.y);
    return middle + metal::copysign(metal::length(float2(0.5F * (straight.x - straight.y), twist)), middle);
}

// --- [LIGHT]

template <typename Records>
[[gnu::always_inline]] static inline auto received(const Records lamps, const uint count, const float3 point, const float3 normal, const float3 ground, const float aspect) -> float {
    const auto level = [&](const float3 direction) { return safe_normalize(direction - metal::dot(direction, ground) * ground); };
    const float3 downhill = level(normal);
    return fold(Steps<metal_most_lamps>(count), 0.0F, [&](const uint index, const float held) {
        const shading::Light lamp{lamps[index]};
        const float3 heading = level(float3(lamp.held.center) - float(!lamp.distant()) * point);
        const bool directed = metal::any(downhill != 0.0F) && metal::any(heading != 0.0F);
        const float weight = directed ? metal::mix(aspect, 1.0F, metal::abs(metal::dot(downhill, heading))) : 1.0F;
        return held + weight * rec709_luma(lamp.irradiance(point, normal));
    });
}

}
#endif
