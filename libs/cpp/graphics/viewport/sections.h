#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <stdint.h>
#endif

#include "graphics/shading/camera.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "view.h"

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { viewport_section_most_planes = 8U, viewport_section_curve_vertices MEANING("Vertices drawn for each triangle of a mesh whose cut is filled by its curve") = 12U };

typedef enum viewport_section_constant : uint32_t {
    viewport_section_constant_notched MEANING("True takes away only what lies beyond every plane, as a cutaway does. False takes away what lies beyond any of them, as a section box does"),
    viewport_section_constant_colored MEANING("True writes the color each corner carries to a fifth attachment, white on a cut")
} viewport_section_constant;

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct viewport_section {
    shading_camera_view camera;
    viewport_plane planes MEANING("Planes whose normal points to the side taken away")[viewport_section_most_planes];
    uint32_t count PARAMETER(parameter_unit_one, 0U, viewport_section_most_planes, "Planes used, 0 for the whole model");
    float tolerance PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Distance from a plane within which a face counts as lying in it") USUAL(0.0F, 0.001F);
} viewport_section;

static_assert(sizeof(viewport_section) == 440U && alignof(viewport_section) == 4U);
static_assert(__builtin_offsetof(viewport_section, planes) == 144U && __builtin_offsetof(viewport_section, count) == 432U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
namespace viewport {

static inline auto beyond(const viewport_plane plane, const float3 point) -> float { return metal::dot(plane.normal(), point - float3(plane.origin)); }

static inline auto taken(constant viewport_section& section, const float3 point, const bool notched) -> bool {
    const Steps<viewport_section_most_planes> planes(section.count);
    const uint passed = fold(planes, 0U, [&](const uint index, const uint held) { return held + uint(beyond(section.planes[index], point) > -section.tolerance); });
    return planes.count > 0U && passed >= (notched ? planes.count : 1U);
}

}
#endif
