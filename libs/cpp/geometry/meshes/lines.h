#pragma once

#include <stddef.h>
#include <stdint.h>

#include "atlas.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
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
    const mesh_line_point* _Nullable points MEANING("Points in the order they were drawn. One point is a dab of its own");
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

typedef struct mesh_line_reading {
    float distance MEANING("Meters to the middle of the line whose stroke lies nearest, the largest number where none is within reach");
    float height MEANING("Meters above that place against gravity, less than 0 below it and the largest number where none is within reach");
    float along MEANING("Meters from the start of the line");
    float side MEANING("1 to the left of the line seen from outside, -1 to its right, 0 beside a single point");
    float width;
    float pressure;
    uint32_t line MEANING("Index of the line, the greatest value where none is within reach");
} mesh_line_reading;

typedef struct mesh_line_planes {
    float* _Nullable distances MEANING("Meters to the middle of the nearest line, the largest number where none is within reach. Null for what is not wanted");
    float* _Nullable heights MEANING("Meters above that place against gravity, the largest number where none is within reach");
    packed_float4* _Nullable strokes MEANING("Meters from the start of the line, side, width and pressure");
    uint32_t* _Nullable lines MEANING("Index of the line, the greatest value where none is within reach");
} mesh_line_planes;

static_assert(sizeof(mesh_line_planes) == 32U && sizeof(mesh_edge_search) == 16U && sizeof(mesh_line_point) == 20U && sizeof(mesh_line) == 24U && sizeof(mesh_segment) == 52U
              && sizeof(mesh_line_reading) == 28U);

typedef struct mesh_lines mesh_lines;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Takes drawn curves, painted strokes and points, or a datum such as the ground") mesh_status mesh_lines_create(
    const mesh_line* _Nullable lines, size_t count, mesh_lines* _Nullable* _Nonnull made);

[[gnu::nothrow]] MEANING("Finds the edges of one kind on a body") mesh_status mesh_lines_find(
    const mesh_scene* scene, const mesh_edge_search* search, const uint32_t* _Nullable cancelled, double* _Nullable share, mesh_lines* _Nullable* _Nonnull found);

[[gnu::nothrow]] MEANING("Straight pieces that live as long as the lines") size_t mesh_lines_segments_read(const mesh_lines* lines, const mesh_segment* _Nullable* _Nonnull segments);

[[gnu::nothrow]] MEANING("Nearest line to each site, the last one drawn where strokes lie over each other. Edges on the far side of a thin body are passed over") mesh_status mesh_lines_measure(
    const mesh_lines* lines, const mesh_scene* scene, const mesh_site* _Nullable sites, size_t count, float reach, packed_float3 up, mesh_line_reading* _Nullable readings);

[[gnu::nothrow]] MEANING("The same readings under every texel of a window as planes, exact at each of them") mesh_status mesh_atlas_lines_measure(const mesh_atlas* atlas,
    const mesh_scene* scene,
    uint32_t body,
    const mesh_window* window,
    const mesh_lines* lines,
    float reach,
    packed_float3 up,
    const uint32_t* _Nullable cancelled,
    double* _Nullable share,
    const mesh_line_planes* planes);

[[gnu::nothrow]] void mesh_lines_destroy(mesh_lines* _Nullable lines);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
