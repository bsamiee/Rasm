#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/primitives.h"

#include "model.h"
#include "view.h"

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <stdint.h>
#endif

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t {
    viewport_none = ~0U,
    viewport_most_segments = 1U << 28U,
    viewport_most_steps MEANING("Lines one level can draw") = 1U << 12U,
    viewport_most_levels = 64U,
    viewport_most_pens = 16U,
    viewport_most_samples MEANING("Samples along one segment") = 1U << 14U,
    viewport_turning MEANING("Set in the end of a segment where a face turns away from the eye within an edge, beside the number of that triangle") = 1U << 31U
};

// --- [TYPES] ---------------------------------------------------------------------------

// --- [KINDS]

typedef enum __attribute__((flag_enum)) viewport_line_flags : uint32_t {
    viewport_line_flags_none = 0U,
    viewport_line_flags_cut MEANING("Where a cutting plane meets the model") = 1U << 0U,
    viewport_line_flags_contour MEANING("Where a surface turns away from the eye") = 1U << 1U,
    viewport_line_flags_boundary MEANING("Free edge of an open surface, or a line that has no surface") = 1U << 2U,
    viewport_line_flags_object MEANING("Edge between two parts") = 1U << 3U,
    viewport_line_flags_material MEANING("Edge between two materials") = 1U << 4U,
    viewport_line_flags_crease MEANING("Edge where the surface folds") = 1U << 5U,
    viewport_line_flags_mark MEANING("Edge an author marked") = 1U << 6U,
    viewport_line_flags_level MEANING("Line of one height, or of one value of a study") = 1U << 7U,
    viewport_line_flags_shade MEANING("Where light gives way to shade") = 1U << 8U
} viewport_line_flags;

typedef struct viewport_pen_stroke {
    uint32_t stroke MEANING("Row of the vector_stroke, viewport_none to leave these parts out");
    uint32_t beneath MEANING("Row of the stroke under it, as a halo that parts it from what it crosses. viewport_none for none");
    uint32_t beneath_paint MEANING("Row of the paint of that halo. viewport_none takes away what lies there, where lines gather their ink");
    uint32_t paint MEANING("Row of its paint, or of the first of several");
    uint32_t paints MEANING("Paints from that row on, one for each material by its number. 0 for one paint alone");
} viewport_pen_stroke;

typedef struct viewport_pen {
    viewport_line_flags kinds MEANING("Kinds it draws. A line of several kinds goes to the pen that holds the first of them, in the order above");
    viewport_pen_stroke visible;
    viewport_pen_stroke hidden MEANING("Parts behind a surface");
    viewport_pen_stroke within MEANING("Parts of a cut between two solids that show one material. Without identities no part is one");
} viewport_pen;

static_assert(sizeof(viewport_pen) == 64U && alignof(viewport_pen) == 4U);

// --- [MODEL]

typedef struct viewport_edge {
    uint32_t ends MEANING("Vertices of the body")[2];
    uint32_t faces MEANING("Triangles on both sides, viewport_none where there is none")[2];
} viewport_edge;

typedef struct viewport_topology {
    DEVICE_POINTER(viewport_edge) edges MEANING("GPU address of the edges of the body");
    DEVICE_POINTER(metal::packed_uint3) sides MEANING("GPU address of the three edges of each triangle, from each corner to the next");
    DEVICE_POINTER(uint) marks MEANING("GPU address of a number for each edge, above 0 where an author marked it. 0 for a body without marks");
    DEVICE_POINTER(float) attributes MEANING("GPU address of the number each vertex carries for lines of equal value. 0 for a body without them");
    uint32_t first_edge MEANING("Edges that can draw a line, of all bodies before it");
    uint32_t first_triangle MEANING("Triangles of all bodies before it");
    uint32_t first_vertex MEANING("Vertices of all bodies before it");
    uint32_t drawn_edges MEANING("Edges of the body that can draw a line, the first of its list");
} viewport_topology;

static_assert(sizeof(viewport_edge) == 16U && alignof(viewport_edge) == 4U);
static_assert(sizeof(viewport_topology) == 48U && alignof(viewport_topology) == 8U && __builtin_offsetof(viewport_topology, drawn_edges) == 44U);

// --- [LEVELS]

typedef enum __attribute__((enum_extensibility(closed))) viewport_field : uint32_t {
    viewport_field_distance MEANING("Meters beyond a plane, for cuts, storeys and heights"),
    viewport_field_facing MEANING("Cosine of the surface to the eye, whose zero is the contour of a smooth surface"),
    viewport_field_light MEANING("Cosine of the surface to a light, whose zero parts light from shade"),
    viewport_field_attribute MEANING("Number each vertex carries")
} viewport_field;

typedef struct SUBJECT(form) viewport_level {
    viewport_plane plane MEANING("Plane a distance is taken from");
    packed_float4 light MEANING("Point of a lamp with w at 1, or the direction toward a far light with w at 0");
    viewport_field field;
    viewport_line_flags kind MEANING("The one kind of line it draws");
    float first MEANING("Value of the first line");
    float interval MEANING("Rise from one line to the next, infinity for a single line");
    uint32_t count PARAMETER(parameter_unit_one, 0U, viewport_most_steps, "Lines, counted up from the first");
    uint32_t cut MEANING("Plane of the section it draws the cut of, counted from 1, which then stands in for the plane above. 0 for any other line");
    uint32_t material MEANING("Material whose surfaces it is drawn on, as a site beside a building. viewport_every_surface for each");
} viewport_level;

static_assert(sizeof(viewport_level) == 80U && alignof(viewport_level) == 4U && __builtin_offsetof(viewport_level, light) == 36U);

// --- [DRAWING]

typedef struct SUBJECT(form) viewport_lines {
    viewport_section section;
    uint32_t bodies PARAMETER(parameter_unit_one, 1U, UINT32_MAX, "Bodies drawn");
    uint32_t edges MEANING("Edges that can draw a line, of all bodies");
    uint32_t triangles MEANING("Triangles of all bodies");
    uint32_t vertices MEANING("Vertices of all bodies");
    uint32_t pens PARAMETER(parameter_unit_one, 1U, viewport_most_pens, "Pens given");
    uint32_t levels PARAMETER(parameter_unit_one, 0U, viewport_most_levels, "Levels given");
    uint32_t segments PARAMETER(parameter_unit_one, 1U, viewport_most_segments, "Segments there is room for");
    uint32_t samples PARAMETER(parameter_unit_one, 1U, UINT32_MAX, "Samples there is room for, one for each length of spacing the lines cover");
    uint32_t joints PARAMETER(parameter_unit_one, 1U, UINT32_MAX, "Joints there is room for");
    uint32_t ribbons PARAMETER(parameter_unit_one, 1U, UINT32_MAX, "Ribbons there is room for");
    float crease PARAMETER(parameter_unit_radian, 0.0F, 3.1415927F, "Turn between two faces above which their edge is a crease") USUAL(0.1745329F, 1.0471976F);
    float spacing PARAMETER(parameter_unit_pixel, 0.125F, INFINITY, "Distance between two samples along a line") USUAL(0.5F, 4.0F);
    float margin PARAMETER(parameter_unit_pixel, 0.0F, INFINITY, "Distance beyond the picture at which a line ends, wider than any stroke");
    float bias PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its distance a line may lie behind a surface and still count as in view") USUAL(0.0F, 0.01F);
    uint32_t steadied PARAMETER(parameter_unit_one, 0U, 16U, "Samples on either side whose majority decides whether a place is in view, so a line does not flicker");
    uint32_t stations PARAMETER(
        parameter_unit_one, 0U, viewport_most_samples, "Samples from one joint to the next along a segment, where a stroke follows values that change within it. 0 for joints at its ends alone");
    float reach PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Distance in meters added to that margin, for strokes whose width is in meters");
} viewport_lines;

#ifndef __METAL_VERSION__
typedef struct SUBJECT(form) viewport_drawing {
    viewport_lines lines;
    const viewport_pen* pens;
    const viewport_level* _Nullable levels;
} viewport_drawing;

typedef struct viewport_mesh {
    const packed_float3* _Nullable COUNTED_BY(vertex_count) positions MEANING("One place per vertex, null for an empty mesh");
    const uint32_t* _Nullable COUNTED_BY(3ULL * triangle_count) triangles MEANING("Three vertices for each triangle");
    const uint32_t* _Nullable COUNTED_BY(2ULL * line_count) lines
        MEANING("Two vertices for each line an author drew. One that runs along an edge of the surface marks it, and any other is an edge without a triangle");
    const packed_float3* _Nullable normals MEANING("Outward normal at each triangle corner, or at each vertex. Null for flat faces");
    const uint32_t* _Nullable slots MEANING("Material slot of each triangle, null for one");
    const uint32_t* _Nullable parts MEANING("Part each triangle belongs to, null for one");
    uint32_t vertex_count;
    uint32_t triangle_count;
    uint32_t line_count;
    viewport_vertex_flags by_vertex MEANING("Whether its normals go by vertex, in place of by triangle corner");
} viewport_mesh;

typedef struct viewport_edge_counts {
    uint32_t written MEANING("Edges of the mesh, 0 where memory ran out");
    uint32_t drawn MEANING("Those that can draw a line in some view, which come first. Any other lies inside a smooth surface of one part and material");
} viewport_edge_counts;
#endif

typedef enum __attribute__((enum_extensibility(closed))) viewport_drawing_role : uint32_t {
    viewport_drawing_role_bodies
    MEANING("One viewport_body for each body. The buffers their addresses name are reached by the operation. A cut takes the part of the triangle it crosses, and its material too where "
            "the body states viewport_none. Where the surfaces name a cut by the first part of its body, as a fill does, so do its lines. The surfaces bound before it hide lines, and without any "
            "every line is "
            "in view. With identities a cut is left out where another solid covers its own, and drawn once where two solids touch") = viewport_surface_roles,
    viewport_drawing_role_topologies MEANING("One viewport_topology for each body, in the same order. Their buffers are reached too"),
    viewport_drawing_role_segments MEANING("viewport_segment rows, those of one chain in its order"),
    viewport_drawing_role_joints
    MEANING("vector_joint rows. Their values are meters from the eye, meters to the surface behind, meters under the surface in front, and the turn between the faces on both sides. "
            "Where nothing lies behind, the second is 2^20"),
    viewport_drawing_role_distances MEANING("Distance of each joint along its path in meters, by which a stroke places its dashes"),
    viewport_drawing_role_paths MEANING("One vector_ribbon_path for each chain"),
    viewport_drawing_role_ribbons
    MEANING("One vector_ribbon for each unbroken stretch in view or hidden, with the number of its part as identity. One that goes all the way round starts at the first joint and ends at "
            "the end of the last piece"),
    viewport_drawing_role_counts MEANING("One viewport_line_counts")
} viewport_drawing_role;

static_assert(sizeof(viewport_lines) == 528U && alignof(viewport_lines) == 4U && __builtin_offsetof(viewport_lines, crease) == 500U);

// --- [RESULTS]

typedef struct viewport_segment {
    packed_float3 start;
    packed_float3 end MEANING("A line of equal value keeps the higher side on its left, seen from outside, unless its chain runs the other way");
    packed_float4 kept MEANING("Two stretches a section leaves, from start to end as shares of the length. One that ends where it starts is empty");
    float turn MEANING("Radians between the faces on both sides, below 0 for an inner corner and 0 for a line across a face");
    float slack MEANING("Meters a surface may stand in front of it and leave it in view, as the contour of a smooth surface lies inside its flat faces");
    viewport_line_flags kinds MEANING("Every kind it is");
    uint32_t pen MEANING("Row of its pen");
    uint32_t object MEANING("Part it belongs to, the one that faces the eye where two meet");
    uint32_t material;
    uint32_t body;
    uint32_t place MEANING("Edge of the body it is, or triangle it crosses");
    uint32_t level MEANING("Row of its level, viewport_none for an edge");
    uint32_t step MEANING("Line of that level, counted from 0");
    uint32_t chain;
    uint32_t ends MEANING("What both ends lie on: a vertex or a viewport_turning for an edge, an edge for a level")[2];
} viewport_segment;

typedef struct viewport_line_counts {
    uint32_t segments MEANING("Rows the view takes, whether there is room or not. Past the room of one row, the rows after it are not counted and are 0");
    uint32_t paths;
    uint32_t samples;
    uint32_t joints;
    uint32_t ribbons;
    uint32_t drawn MEANING("Ribbons written, 0 where any row had no room");
    uint32_t height MEANING("One row of the indirect ribbon dispatch");
    uint32_t depth MEANING("One layer of the indirect ribbon dispatch");
} viewport_line_counts;

typedef struct viewport_junction {
#ifdef __METAL_VERSION__
    metal::atomic_uint key;
    metal::atomic_uint lines;
    metal::atomic_uint total;
#else
    uint32_t key MEANING("Number of the vertex under that of the pen, counted from 1. 0 for a free row");
    uint32_t lines MEANING("Segments of one pen that end at a vertex");
    uint32_t total MEANING("Sum of their numbers, which gives either of two from the other");
#endif
} viewport_junction;

typedef enum __attribute__((enum_extensibility(closed))) viewport_line_state : uint32_t {
    viewport_line_state_gone MEANING("Nothing is drawn"),
    viewport_line_state_shown,
    viewport_line_state_hidden,
    viewport_line_state_within MEANING("Between two solids of one material")
} viewport_line_state;

typedef struct viewport_line_sample {
    float distance MEANING("Meters from the eye");
    float behind MEANING("Meters from the line to the surface behind it, below 0 where one stands in front");
    viewport_line_state state;
    uint32_t entered MEANING("1 where the line comes into the picture");
} viewport_line_sample;

static_assert(sizeof(viewport_segment) == 92U && alignof(viewport_segment) == 4U && __builtin_offsetof(viewport_segment, kept) == 24U);
static_assert(sizeof(viewport_line_counts) == 32U && __builtin_offsetof(viewport_line_counts, drawn) == 20U);
static_assert(sizeof(viewport_junction) == 12U && sizeof(viewport_line_sample) == 16U);

#ifndef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]]
MEANING("Finds the edges of a mesh, each with the first two triangles beside it, those that can draw a line before the others and both in the order of their vertices. Vertices at one place count as "
        "one, so a seam of normals is no free edge, and a triangle that closes to a line, as at a pole, parts no two faces. Takes room for three edges for each triangle and one for each line")
viewport_edge_counts
viewport_edges_write(const viewport_mesh* __attribute__((noescape)) mesh,
    viewport_edge* _Nullable __attribute__((noescape)) edges MEANING("Null for a mesh with no triangles or lines"),
    uint32_t* _Nullable __attribute__((noescape)) sides MEANING("Three edges for each triangle, from each corner to the next"),
    uint32_t* _Nullable __attribute__((noescape)) marks MEANING("One number for each edge, 1 where a line runs along it"));
#endif

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
