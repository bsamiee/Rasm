#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <stdint.h>
#endif

#include "graphics/shading/camera.h"
#include "graphics/shading/geometry.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "view.h"

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { viewport_section_most_planes = 8U };

typedef enum viewport_section_constant : uint32_t {
    viewport_section_constant_notched MEANING("True takes away only what lies beyond every plane, as a cutaway does. False takes away what lies beyond any of them, as a section box does")
} viewport_section_constant;

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct viewport_body {
#ifdef __METAL_VERSION__
    const device packed_float3* positions;
    const device uint* triangles;
    const device packed_float3* normals;
    const device uint* slots;
    const device uint* materials;
    const device uint* parts;
#else
    uint64_t positions MEANING("GPU address of the vertices");
    uint64_t triangles MEANING("GPU address of three vertices for each triangle, counterclockwise from outside");
    uint64_t normals MEANING("GPU address of the outward normal at each triangle corner, 0 for flat faces");
    uint64_t slots MEANING("GPU address of the material slot of each triangle, 0 for one slot numbered 0");
    uint64_t materials MEANING("GPU address of the material in each slot, 0 to count slots up from the body's own material");
    uint64_t parts MEANING("GPU address of the part each triangle belongs to, counted from 0 and added to the number of the object. 0 for a body of one part");
#endif
    packed_float3 x MEANING("Meters in the scene for one unit along the first axis of the body");
    packed_float3 y;
    packed_float3 z;
    packed_float3 origin;
    uint32_t object MEANING("Number of the object, or of its first part");
    uint32_t material MEANING("Material of slot 0, used where no list of materials is given");
    uint32_t cut_material MEANING("Material a cut through this body shows");
    uint32_t precedence MEANING("Decides which of two overlapping bodies a cut shows. The greater wins, then the later");
    uint32_t closed MEANING("1 for a body whose faces enclose a volume");
    uint32_t reserved;
} viewport_body;

typedef struct viewport_section {
    metal_depth_view camera;
    viewport_plane planes[viewport_section_most_planes] MEANING("Planes whose normal points to the side taken away");
    uint32_t count PARAMETER(parameter_unit_one, 0U, viewport_section_most_planes, "Planes used, 0 for the whole model");
    uint32_t open MEANING("1 fills the cut of a body that encloses no volume too");
    float tolerance PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Distance from a plane within which a face counts as lying in it") USUAL(0.0F, 0.001F);
} viewport_section;

static_assert(sizeof(viewport_body) == 120U && alignof(viewport_body) == 8U);
static_assert(__builtin_offsetof(viewport_body, x) == 48U && __builtin_offsetof(viewport_body, object) == 96U);
static_assert(sizeof(viewport_section) == 476U && alignof(viewport_section) == 4U);
static_assert(__builtin_offsetof(viewport_section, planes) == 176U && __builtin_offsetof(viewport_section, count) == 464U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
namespace viewport {

struct Opening {
    float distance;
    uint plane;

    auto found() const -> bool { return metal::isfinite(distance); }
};

static inline auto beyond(const viewport_plane plane, const float3 point) -> float { return metal::dot(plane.normal(), point - float3(plane.origin)); }

static inline auto opening(constant viewport_section& section, const shading::Ray_segment ray, const bool notched) -> Opening {
    struct Kept {
        float opened;
        float closed;
        uint plane;
        bool possible;
    };

    const float sense = notched ? -1.0F : 1.0F;
    const Kept kept = fold(Steps<viewport_section_most_planes>(section.count), Kept{-INFINITY, INFINITY, 0U, true}, [&](const uint index, const Kept held) {
        const viewport_plane plane = section.planes[index];
        const float along = metal::dot(plane.normal(), ray.direction);
        const float outside = beyond(plane, ray.origin);
        const float reach = sense * (-outside / along);
        const bool opens = along < 0.0F && reach > held.opened;
        return Kept{
            opens ? reach : held.opened, along > 0.0F ? metal::min(held.closed, reach) : held.closed, opens ? index : held.plane, held.possible && (along != 0.0F || (outside > 0.0F) == notched)
        };
    });
    const float distance = sense * kept.opened;
    return {kept.possible && kept.opened < kept.closed && distance > 0.0F ? distance : INFINITY, kept.plane};
}

}
#endif
