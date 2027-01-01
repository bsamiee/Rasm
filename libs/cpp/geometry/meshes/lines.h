#pragma once

#include <stddef.h>
#include <stdint.h>

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"

#include "scene.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) mesh_edge_kind : uint32_t {
    mesh_edge_kind_convex MEANING("Arris, where the faces turn away from each other"),
    mesh_edge_kind_concave MEANING("Inner corner, where the faces turn toward each other"),
    mesh_edge_kind_boundary MEANING("Free edge of an open surface"),
    mesh_edge_kind_contact MEANING("Where another body touches or crosses this one")
} mesh_edge_kind;

typedef struct mesh_edge_search {
    uint32_t body;
    mesh_edge_kind kind;
    float crease PARAMETER(parameter_unit_radian, 0.0F, 3.1415927F, "Least turn between faces that makes an edge") USUAL(0.1745329F, 1.0471976F);
    float gap PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Greatest distance between bodies that touch") USUAL(0.0005F, 0.01F);
} mesh_edge_search;

typedef struct mesh_line_point {
    packed_float3 place MEANING("Meters in the scene");
    float width PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Width of the stroke, 0 for a line without one");
    float pressure PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Strength of the stroke");
} mesh_line_point;

typedef struct mesh_line {
    const mesh_line_point* _Nullable COUNTED_BY(count) points MEANING("Points in the order they were drawn. One point is a dab of its own");
    size_t count;
    uint32_t closed MEANING("1 to join the last point to the first");
    uint32_t reserved;
} mesh_line;

typedef struct mesh_segment {
    mesh_line_point start;
    mesh_line_point end;
    packed_float2 along MEANING("Meters from the start of the line to both ends");
    uint32_t line MEANING("Index of the line it was cut from, or the other body at a contact");
} mesh_segment;

static_assert(sizeof(mesh_edge_search) == 16U && sizeof(mesh_line_point) == 20U && sizeof(mesh_line) == 24U && sizeof(mesh_segment) == 52U);

typedef struct REFERENCE SENDABLE mesh_lines mesh_lines;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Takes drawn curves, painted strokes and points, or a datum such as the ground") mesh_status mesh_lines_create(
    const mesh_line* _Nullable COUNTED_BY(count) lines __attribute__((noescape)), size_t count, mesh_lines* _Nullable* _Nonnull made);

[[gnu::nothrow]] MEANING("Finds the edges of one kind on a body") mesh_status mesh_lines_find(
    const mesh_scene* scene, const mesh_edge_search* search, const uint32_t* _Nullable cancelled, double* _Nullable share, mesh_lines* _Nullable* _Nonnull found);

[[gnu::nothrow]] MEANING("Straight pieces that live as long as the lines") size_t mesh_lines_segments_read(const mesh_lines* lines, const mesh_segment* _Nullable* _Nonnull segments);

[[gnu::nothrow]] MEANING("Nearest line to each place, exact at every texel, the last one drawn where strokes lie over each other. Edges on the far side of a thin body are passed over. Distances are "
                         "the meters to the middle of the line whose stroke lies nearest, and heights the meters above that place against gravity, less than 0 below it. Strokes hold the meters from "
                         "the start of the line, 1 to its left seen from outside, -1 to its right and 0 beside a single point, the width and the pressure. Numbers give the line. Where none is within "
                         "reach, distance and height are the largest number and the line is the greatest value. Null for what is not wanted") mesh_status
mesh_lines_measure(const mesh_lines* lines,
    const mesh_places* places,
    float reach,
    packed_float3 up,
    const uint32_t* _Nullable cancelled,
    double* _Nullable share,
    float* _Nullable distances,
    float* _Nullable heights,
    packed_float4* _Nullable strokes,
    uint32_t* _Nullable numbers);

[[gnu::nothrow]] void mesh_lines_destroy(mesh_lines* _Nullable lines);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
