#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/primitives.h"

#include "view.h"

#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "graphics/shading/numerics/iteration.h"
#else
#include <stdint.h>
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { viewport_section_curve_vertices MEANING("Vertices drawn for each triangle of a mesh whose cut is filled by its curve") = 12U };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [BODIES]

typedef enum __attribute__((enum_extensibility(closed))) viewport_fill : uint32_t {
    viewport_fill_none MEANING("Nothing, for a sheet whose cut is a line alone"),
    viewport_fill_solid MEANING("All its faces enclose, for a body without holes in them"),
    viewport_fill_enclosed MEANING("Every place the cut closes around, for a mesh left open elsewhere, as a wall without its ends"),
    viewport_fill_below MEANING("All that lies under the cut, against the up of its plane, as earth under a terrain")
} viewport_fill;

typedef enum __attribute__((flag_enum)) viewport_vertex_flags : uint32_t {
    viewport_vertex_flags_none = 0U,
    viewport_vertex_flags_normals = 1U << 0U,
    viewport_vertex_flags_colors = 1U << 1U
} viewport_vertex_flags;

typedef struct viewport_body {
    DEVICE_POINTER(packed_float3) positions MEANING("GPU address of the vertices");
    DEVICE_POINTER(uint) triangles MEANING("GPU address of three vertices for each triangle, counterclockwise from outside");
    DEVICE_POINTER(packed_float3) normals MEANING("GPU address of three floats for the outward normal at each triangle corner, 0 for flat faces");
    DEVICE_POINTER(uint) slots MEANING("GPU address of the material slot of each triangle, 0 for one slot numbered 0");
    DEVICE_POINTER(uint) materials MEANING("GPU address of the material in each slot, 0 to count slots up from the body's own material");
    DEVICE_POINTER(uint)
    parts MEANING("GPU address of the part each triangle belongs to, counted from 0 and added to the number of the object. 0 for a body of one part. A cut names the first part, so solids "
                  "a cut tells apart are bodies of their own");
    DEVICE_POINTER(half4)
    colors MEANING("GPU address of four half floats for the color at each triangle corner, linear with its opacity apart, which multiplies that of the material, as a scan has. 0 for none");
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
    viewport_vertex_flags by_vertex MEANING("Which of its normals and colors go by vertex, in place of by triangle corner");
    uint32_t reserved;

#ifdef __METAL_VERSION__
    auto draws(const uint triangle) const -> bool { return count == 0U || triangle < count; }

    auto corner(const uint at) const -> float3 { return float3(positions[triangles[at]]); }

    auto normal(const uint at) const -> float3 {
        const float3 stored = normals != nullptr ? float3(normals[(by_vertex & viewport_vertex_flags_normals) != 0U ? triangles[at] : at]) : float3(0.0F);
        const uint first = at / 3U * 3U;
        const auto flat = [&] { return metal::cross(corner(first + 1U) - corner(first), corner(first + 2U) - corner(first)); };
        return metal::any(stored != 0.0F) ? stored : flat();
    }

    auto color(const uint at) const -> float4 { return colors != nullptr ? float4(colors[(by_vertex & viewport_vertex_flags_colors) != 0U ? triangles[at] : at]) : float4(1.0F); }

    auto identity(const uint triangle) const -> viewport_identity {
        const uint slot = slots != nullptr ? slots[triangle] : 0U;
        return {object + (parts != nullptr ? parts[triangle] : 0U), materials != nullptr ? materials[slot] : material + slot, 0U};
    }
#endif
} viewport_body;

static_assert(sizeof(viewport_body) == 136U && alignof(viewport_body) == 8U);
static_assert(__builtin_offsetof(viewport_body, x) == 56U && __builtin_offsetof(viewport_body, object) == 104U && __builtin_offsetof(viewport_body, fill) == 120U);

// --- [SECTIONS]

typedef struct viewport_section {
    shading_camera_view camera;
    viewport_cut cut;
    float tolerance PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Distance from a plane within which a face counts as lying in it") USUAL(0.0F, 0.001F);
} viewport_section;

static_assert(sizeof(viewport_section) == 460U && alignof(viewport_section) == 4U && __builtin_offsetof(viewport_section, cut) == 160U);

typedef enum __attribute__((enum_extensibility(closed))) viewport_section_constant : uint32_t {
    viewport_section_constant_notched MEANING("True for a section whose cut is notched, which is then taken away pixel by pixel. A box is clipped before that"),
    viewport_section_constant_colored MEANING("True writes the color each corner carries to a fifth attachment, white on a cut"),
    viewport_section_constant_selected MEANING("True when the instance list selects bodies by index")
} viewport_section_constant;

// --- [DRAWS]

typedef enum __attribute__((enum_extensibility(closed))) viewport_model_role : uint32_t {
    viewport_model_role_colors MEANING("Color each corner of a body carries, white on a cut. The surfaces go to the roles before it") = viewport_surface_roles,
    viewport_model_role_bodies MEANING("One viewport_body for each body. The buffers their addresses name are reached by the operation"),
    viewport_model_role_scene MEANING("Depths of the surfaces that hide layers, as the camera codes them. Left out, nothing hides one"),
    viewport_model_role_nearest MEANING("Meters along the view to what is drawn there, where more than those surfaces is"),
    viewport_model_role_picture MEANING("Linear picture the layers are laid over, and which holds them after")
} viewport_model_role;

typedef enum __attribute__((flag_enum)) viewport_batch_flags : uint32_t {
    viewport_batch_flags_none = 0U,
    viewport_batch_flags_faces MEANING("Shows their faces") = 1U << 0U,
    viewport_batch_flags_solids MEANING("Fills the cuts of the solids among them") = 1U << 1U,
    viewport_batch_flags_curves MEANING("Fills the cuts of the open meshes and terrains among them") = 1U << 2U,
    viewport_batch_flags_all = 7U
} viewport_batch_flags;

typedef struct viewport_batch {
    uint32_t first MEANING("First of its bodies among those shown");
    uint32_t count PARAMETER(parameter_unit_one, 1U, 0xFFFFFFFFU, "Bodies, one after the other");
    uint32_t triangles PARAMETER(parameter_unit_one, 1U, 0x15555555U, "Triangles of the largest of them. Bodies of like size draw together without waste");
    viewport_batch_flags work;
} viewport_batch;

static_assert(sizeof(viewport_batch) == 16U && alignof(viewport_batch) == 4U);

// --- [LAYERS]

enum : uint32_t { viewport_most_layers = 4U };

typedef struct viewport_layers {
    packed_float4 tint MEANING("Multiplies the color and the opacity of every surface");
    float facing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its opacity a surface keeps where it faces the eye. 1 for the same at every angle");
    float rim PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Power that draws the opacity toward the edge of a shape") USUAL(1.0F, 8.0F);
    uint32_t focus MEANING("First part that keeps all of its opacity");
    uint32_t focused MEANING("Parts from that one on that keep it too");
    float others PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its opacity every other part keeps");
    float hidden PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its opacity a surface keeps just behind the scene");
    float fade PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Distance behind the scene at which a surface is gone, infinity for never");
    float bias PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its distance a surface may lie behind the scene and still count as in front") USUAL(0.0F, 0.05F);
    float stain PARAMETER(
        parameter_unit_meter, 0.0F, INFINITY, "Thickness of a solid that colors what is seen through it as its surface is colored, infinity for sheets that color nothing behind them");
    uint32_t ordered PARAMETER(parameter_unit_one, 0U, viewport_most_layers, "Nearest surfaces laid over one another in order. All others mix by their density");
    float falloff PARAMETER(parameter_unit_per_meter, 0.0F, INFINITY, "Loss of weight in that mix with distance from the eye") USUAL(0.0F, 4.0F);
    float rest PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its opacity that mix keeps");
    uint32_t colors MEANING("Colors bound by the number of a material, linear with their opacity apart. 0 for white");
} viewport_layers;

static_assert(sizeof(viewport_layers) == 68U && alignof(viewport_layers) == 4U && __builtin_offsetof(viewport_layers, facing) == 16U);

#ifndef __METAL_VERSION__
typedef struct viewport_model {
    viewport_section section;
    uint32_t bodies PARAMETER(parameter_unit_one, 1U, 0xFFFFFFFFU, "Rows of the bodies");
    const uint32_t* _Nullable COUNTED_BY(shown_count) shown MEANING("Row of each body shown, so a view can leave some out. Null shows all rows in order");
    const viewport_batch* _Nullable COUNTED_BY(batch_count) batches;
    const viewport_layers* _Nullable layers MEANING("Lays the faces over a picture as see-through layers, in place of filling the surfaces");
    const packed_float4* _Nullable colors MEANING("Color of each material for those layers");
    uint32_t shown_count;
    uint32_t batch_count;
} viewport_model;
#endif

#ifdef __METAL_VERSION__

namespace graphics::viewport {

// --- [TYPES] ---------------------------------------------------------------------------

struct Placement {
    metal::float3x3 axes;
    metal::float3x3 facing;
    float3 origin;
    bool mirrored;

    static auto of(const device viewport_body& body) -> Placement {
        const metal::float3x3 axes{float3(body.x), float3(body.y), float3(body.z)};
        const metal::float3x3 facing(metal::cross(axes[1], axes[2]), metal::cross(axes[2], axes[0]), metal::cross(axes[0], axes[1]));
        return {axes, facing, float3(body.origin), metal::dot(axes[0], facing[0]) < 0.0F};
    }

    auto point(const float3 local) const -> float3 { return axes * local + origin; }

    auto outward(const float3 normal) const -> float3 { return (mirrored ? -1.0F : 1.0F) * (facing * normal); }
};

struct Span {
    float first;
    float last;
    uint opening = 0U;
    uint closing = 0U;

    auto clipped(const float inside, const float rate, const uint number) const -> Span {
        const float at = -inside / rate;
        const bool opens = rate > 0.0F && at > first;
        const bool closes = rate < 0.0F && at < last;
        return rate == 0.0F && inside < 0.0F ? Span{INFINITY, -INFINITY} : Span{opens ? at : first, closes ? at : last, opens ? number : opening, closes ? number : closing};
    }

    static auto within(constant viewport_cut& cut, const float3 start, const float3 travel, const Span whole, const float tolerance = 0.0F, const uint own = 0U) -> Span {
        const float sense = cut.notched != 0U ? 1.0F : -1.0F;
        return fold(Steps<viewport_section_most_planes>(cut.count), whole, [&](const uint index, const Span held) {
            const viewport_plane plane = cut.planes[index];
            return index + 1U == own ? held : held.clipped(sense * (plane.beyond(start) + tolerance), sense * metal::dot(plane.normal(), travel), index + 1U);
        });
    }
};

struct Crossing {
    float3 start;
    float3 end;
    uint2 sides;

    static auto of(const metal::float3x3 corners, const float3 heights, const bool3 above) -> Crossing {
#pragma METAL fp math_mode(safe)
#pragma METAL fp contract(off)
        const auto side = [](const bool3 edges) { return edges.x ? 0 : edges.y ? 1 : 2; };
        const auto point = [&](const int high, const int low) { return corners[high] + (corners[low] - corners[high]) * metal::saturate(heights[high] / (heights[high] - heights[low])); };
        const int2 met(side(above && !above.yzx), side(!above && above.yzx));
        return {point(met.x, (met.x + 1) % 3), point((met.y + 1) % 3, met.y), uint2(met)};
    }
};

}

#endif
