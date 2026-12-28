#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <stdint.h>
#endif

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "view.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) viewport_fill : uint32_t {
    viewport_fill_none MEANING("Nothing, for a sheet whose cut is a line alone"),
    viewport_fill_solid MEANING("All its faces enclose, for a body without holes in them"),
    viewport_fill_enclosed MEANING("Every place the cut closes around, for a mesh left open elsewhere, as a wall without its ends"),
    viewport_fill_below MEANING("All that lies under the cut, against the up of its plane, as earth under a terrain")
} viewport_fill;

typedef struct viewport_body {
#ifdef __METAL_VERSION__
    const device packed_float3* positions;
    const device uint* triangles;
    const device packed_float3* normals;
    const device uint* slots;
    const device uint* materials;
    const device uint* parts;
    const device packed_float4* colors;
#else
    uint64_t positions MEANING("GPU address of the vertices");
    uint64_t triangles MEANING("GPU address of three vertices for each triangle, counterclockwise from outside");
    uint64_t normals MEANING("GPU address of the outward normal at each triangle corner, 0 for flat faces");
    uint64_t slots MEANING("GPU address of the material slot of each triangle, 0 for one slot numbered 0");
    uint64_t materials MEANING("GPU address of the material in each slot, 0 to count slots up from the body's own material");
    uint64_t parts MEANING("GPU address of the part each triangle belongs to, counted from 0 and added to the number of the object. 0 for a body of one part. A cut names the first part, so solids "
                           "a cut tells apart are bodies of their own");
    uint64_t colors MEANING("GPU address of a color at each triangle corner, linear with its opacity apart, which multiplies that of the material, as a scan has. 0 for none");
#endif
    packed_float3 x MEANING("Meters in the scene for one unit along the first axis of the body");
    packed_float3 y;
    packed_float3 z;
    packed_float3 origin;
    uint32_t object MEANING("Number of the object, or of its first part");
    uint32_t material MEANING("Material of slot 0, used where no list of materials is given");
    uint32_t cut_material MEANING("Material a cut through this body shows");
    uint32_t precedence MEANING("Decides which of two overlapping bodies a cut shows. The greater wins, then the later");
    viewport_fill fill MEANING("What a cut through this body fills");
    uint32_t count MEANING("Triangles of the body. A draw that asks for more shows nothing beyond them. 0 for as many as the draw asks for");
} viewport_body;

static_assert(sizeof(viewport_body) == 128U && alignof(viewport_body) == 8U);
static_assert(__builtin_offsetof(viewport_body, x) == 56U && __builtin_offsetof(viewport_body, object) == 104U && __builtin_offsetof(viewport_body, fill) == 120U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__
namespace viewport {

struct Placement {
    metal::float3x3 axes;
    metal::float3x3 facing;
    float3 origin;
    bool mirrored;

    [[gnu::always_inline]] static auto of(const device viewport_body& body) -> Placement {
        const metal::float3x3 axes{float3(body.x), float3(body.y), float3(body.z)};
        const metal::float3x3 facing(metal::cross(axes[1], axes[2]), metal::cross(axes[2], axes[0]), metal::cross(axes[0], axes[1]));
        return {axes, facing, float3(body.origin), metal::dot(axes[0], facing[0]) < 0.0F};
    }

    auto point(const float3 local) const -> float3 { return axes * local + origin; }

    auto outward(const float3 normal) const -> float3 { return (mirrored ? -1.0F : 1.0F) * (facing * normal); }
};

static inline auto draws(const device viewport_body& body, const uint triangle) -> bool { return body.count == 0U || triangle < body.count; }

static inline auto corner_normal(const device viewport_body& body, const uint corner) -> float3 {
    const float3 stored = body.normals != nullptr ? float3(body.normals[corner]) : float3(0.0F);
    const auto flat = [&] {
        const auto place = [&](const uint at) { return float3(body.positions[body.triangles[corner / 3U * 3U + at]]); };
        return metal::cross(place(1U) - place(0U), place(2U) - place(0U));
    };
    return metal::any(stored != 0.0F) ? stored : flat();
}

static inline auto corner_color(const device viewport_body& body, const uint corner) -> float4 { return body.colors != nullptr ? float4(body.colors[corner]) : float4(1.0F); }

static inline auto identity_of(const device viewport_body& body, const uint triangle) -> viewport_identity {
    const uint slot = body.slots != nullptr ? body.slots[triangle] : 0U;
    return {body.object + (body.parts != nullptr ? body.parts[triangle] : 0U), body.materials != nullptr ? body.materials[slot] : body.material + slot, 0U};
}

}
#endif
