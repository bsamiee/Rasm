#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <stdint.h>
#endif

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "view.h"

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { viewport_none = ~0U, viewport_most_steps = 1U << 12U, viewport_most_pens = 16U };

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

typedef struct viewport_pen {
    viewport_line_flags kinds MEANING("Kinds it draws. A line of several kinds goes to the pen that holds the first of them, in the order above");
} viewport_pen;

// --- [MODEL]

typedef struct viewport_edge {
    uint32_t ends MEANING("Vertices of the body")[2];
    uint32_t faces MEANING("Triangles on both sides, viewport_none where there is none")[2];
} viewport_edge;

typedef struct viewport_topology {
#ifdef __METAL_VERSION__
    const device viewport_edge* edges;
    const device metal::packed_uint3* sides;
    const device uint* marks;
    const device float* attributes;
#else
    uint64_t edges MEANING("GPU address of the edges of the body");
    uint64_t sides MEANING("GPU address of the three edges of each triangle, from each corner to the next");
    uint64_t marks MEANING("GPU address of a number for each edge, above 0 where an author marked it. 0 for a body without marks");
    uint64_t attributes MEANING("GPU address of the number each vertex carries for lines of equal value. 0 for a body without them");
#endif
    uint32_t first_edge MEANING("Edges of all bodies before it");
    uint32_t first_triangle MEANING("Triangles of all bodies before it");
    uint32_t first_vertex MEANING("Vertices of all bodies before it");
    uint32_t reserved;
} viewport_topology;

typedef struct viewport_lines {
    uint32_t bodies;
    uint32_t triangles MEANING("Triangles of all bodies");
    uint32_t vertices MEANING("Vertices of all bodies");
    uint32_t pens PARAMETER(parameter_unit_one, 0U, viewport_most_pens, "Pens bound");
    uint32_t capacity MEANING("Segments the buffer holds. The counter beside it ends at the number the view needs");
    float crease PARAMETER(parameter_unit_radian, 0.0F, 3.1415927F, "Turn between two faces above which their edge is a crease") USUAL(0.1745329F, 1.0471976F);
} viewport_lines;

// --- [LEVELS]

typedef enum __attribute__((enum_extensibility(closed))) viewport_field : uint32_t {
    viewport_field_distance MEANING("Meters beyond a plane, for cuts, storeys and heights"),
    viewport_field_facing MEANING("Cosine of the surface to the eye, whose zero is the contour of a smooth surface"),
    viewport_field_light MEANING("Cosine of the surface to a light, whose zero parts light from shade"),
    viewport_field_attribute MEANING("Number each vertex carries")
} viewport_field;

typedef struct viewport_level {
    viewport_plane plane MEANING("Plane a distance is taken from");
    packed_float4 light MEANING("Point of a lamp with w at 1, or the direction toward a far light with w at 0");
    viewport_field field;
    viewport_line_flags kind MEANING("The one kind of line it draws");
    float first MEANING("Value of the first line");
    float interval MEANING("Rise from one line to the next, infinity for a single line");
    uint32_t count PARAMETER(parameter_unit_one, 0U, viewport_most_steps, "Lines, counted up from the first");
    uint32_t cut MEANING("Plane of the section it draws the cut of, counted from 1, which then stands in for the plane above. 0 for any other line");
} viewport_level;

typedef struct viewport_level_cell {
    uint32_t first MEANING("Segment of the lowest line that crosses the triangle");
    uint32_t lowest;
    uint32_t count;
} viewport_level_cell;

// --- [RESULTS]

typedef struct viewport_segment {
    packed_float3 start;
    packed_float3 end MEANING("A line of equal value keeps the higher side on its left, seen from outside");
    packed_float4 kept MEANING("Two stretches a section leaves, from start to end as shares of the length. One that ends where it starts is empty");
    float turn MEANING("Radians between the faces on both sides, below 0 for an inner corner and 0 for a line across a face");
    viewport_line_flags kinds MEANING("Every kind it is");
    uint32_t pen;
    uint32_t object MEANING("Part it belongs to, the one that faces the eye where two meet");
    uint32_t material;
    uint32_t body;
    uint32_t place MEANING("Edge of the body it is, or triangle it crosses");
    uint32_t level MEANING("Row of its level, viewport_none for an edge");
    uint32_t step MEANING("Line of that level, counted from 0");
    uint32_t ends MEANING("What both ends lie on, vertices for an edge and edges for a level")[2];
} viewport_segment;

typedef struct viewport_junction {
#ifdef __METAL_VERSION__
    metal::atomic_uint lines;
    metal::atomic_uint total;
#else
    uint32_t lines MEANING("Segments of one pen that end at a vertex. Starts at 0");
    uint32_t total MEANING("Sum of their numbers, which gives either of two from the other. Starts at 0");
#endif
} viewport_junction;

static_assert(sizeof(viewport_pen) == 4U && alignof(viewport_pen) == 4U);
static_assert(sizeof(viewport_edge) == 16U && alignof(viewport_edge) == 4U);
static_assert(sizeof(viewport_topology) == 48U && alignof(viewport_topology) == 8U && __builtin_offsetof(viewport_topology, first_edge) == 32U);
static_assert(sizeof(viewport_lines) == 24U && alignof(viewport_lines) == 4U);
static_assert(sizeof(viewport_level) == 76U && alignof(viewport_level) == 4U && __builtin_offsetof(viewport_level, light) == 36U);
static_assert(sizeof(viewport_level_cell) == 12U && alignof(viewport_level_cell) == 4U);
static_assert(sizeof(viewport_segment) == 84U && alignof(viewport_segment) == 4U && __builtin_offsetof(viewport_segment, kept) == 24U);
static_assert(sizeof(viewport_junction) == 8U && alignof(viewport_junction) == 4U);
