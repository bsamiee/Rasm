#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/light/sources.h"
#include "view.h"
#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <stdint.h>
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { viewport_normal_most_samples = 256U };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) viewport_measure_role : uint32_t {
    viewport_measure_role_scene MEANING("Positions of what can hide a part") = viewport_surface_roles,
    viewport_measure_role_scene_depths MEANING("Its depths as the camera codes them. With positions bound beside them, the nearer of both hides"),
    viewport_measure_role_picture MEANING("Number in red and coverage in green")
} viewport_measure_role;

typedef enum __attribute__((enum_extensibility(closed))) viewport_reading : uint32_t {
    viewport_reading_angle MEANING("Radians between the normal and the axis. Without a picture of normals each flat face reads its own"),
    viewport_reading_heading MEANING("Radians the normal turns about the axis from north by the right hand, missing where it lies along the axis"),
    viewport_reading_reflection MEANING("Radians between the mirrored view and the axis"),
    viewport_reading_height MEANING("Meters along the axis from the origin"),
    viewport_reading_depth MEANING("Meters from the eye along the view"),
    viewport_reading_hidden MEANING("Meters a part lies behind the scene, missing where it is seen"),
    viewport_reading_seen MEANING("Meters from the eye along the view, missing where a part lies behind the scene"),
    viewport_reading_curvature MEANING("Bend of the strongest direction in one over meters, above 0 where the surface stands out. Missing where nothing of the same surface lies beside it"),
    viewport_reading_light MEANING("Light from the lamps over what flat ground that faces the axis receives, or in W/m² where the axis is zero")
} viewport_reading;

typedef struct viewport_measure {
    shading_camera_view camera;
    viewport_reading reading;
    packed_float3 axis MEANING("Unit direction an angle, a heading, a height or the light of a slope is taken against");
    packed_float3 north MEANING("Unit direction across the axis headings start from");
    packed_float3 origin MEANING("Point heights start from");
    float tolerance PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Way a part lies behind the scene before it counts as hidden") USUAL(0.0F, 0.05F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Distance over which a surface bends, so a wide one passes over fine relief") USUAL(0.001F, 1.0F);
    float ambient PARAMETER(parameter_unit_watt_per_square_meter, 0.0F, INFINITY, "Light that reaches every side alike");
    float aspect PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Weight a lamp keeps on a slope that runs across it. 1 lights every slope alike") USUAL(0.0F, 1.0F);
    uint32_t lamps PARAMETER(parameter_unit_one, 0U, shading_most_lamps, "Lamps bound");
} viewport_measure;

typedef enum __attribute__((enum_extensibility(closed))) viewport_normal_role : uint32_t { viewport_normal_role_picture = viewport_surface_roles } viewport_normal_role;

typedef struct viewport_normal_fit {
    shading_camera_view camera;
    float reach PARAMETER(
        parameter_unit_meter, 0.0F, INFINITY, "Distance around a point whose positions its normal is fitted to. It spans the gaps and the noise of a scan, and rounds a corner by as much")
        USUAL(0.005F, 0.5F);
    uint32_t samples PARAMETER(parameter_unit_one, 1U, viewport_normal_most_samples, "Positions read around the point") USUAL(16U, 64U);
} viewport_normal_fit;

#ifndef __METAL_VERSION__
typedef struct viewport_measuring {
    viewport_measure measure;
    const shading_light* _Nullable lamps;
} viewport_measuring;
#endif

// --- [PRESETS]

PRESET(viewport_measure, standard) = {.reading = viewport_reading_angle, .axis = {0.0F, 0.0F, 1.0F}, .north = {0.0F, 1.0F, 0.0F}, .tolerance = 0.005F, .reach = 0.01F, .aspect = 1.0F};

PRESET(viewport_normal_fit, scan) = {.reach = 0.05F, .samples = 32U};

static_assert(sizeof(viewport_measure) == 220U && alignof(viewport_measure) == 4U);
static_assert(__builtin_offsetof(viewport_measure, axis) == 164U && __builtin_offsetof(viewport_measure, tolerance) == 200U);
static_assert(sizeof(viewport_normal_fit) == 168U && alignof(viewport_normal_fit) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
namespace graphics::viewport {

static inline auto angle_between(const float3 direction, const float3 axis) -> float { return metal::precise::atan2(metal::length(metal::cross(direction, axis)), metal::dot(direction, axis)); }

}
#endif
