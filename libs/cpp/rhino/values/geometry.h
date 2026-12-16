#pragma once

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [MODELS] --------------------------------------------------------------------------

// --- [GEOMETRY]

typedef struct rhino_point {
    double x;
    double y;
    double z;
} rhino_point;

typedef struct rhino_vector {
    double x;
    double y;
    double z;
} rhino_vector;

typedef struct rhino_vector2d {
    double x;
    double y;
} rhino_vector2d;

typedef struct rhino_interval {
    double t0;
    double t1;
} rhino_interval;

typedef struct rhino_bounding_box {
    rhino_point min;
    rhino_point max;
} rhino_bounding_box;

typedef struct rhino_line {
    rhino_point from;
    rhino_point to;
} rhino_line;

typedef struct rhino_plane {
    rhino_point origin;
    rhino_vector xaxis;
    rhino_vector yaxis;
    rhino_vector zaxis;
    double equation[4];
} rhino_plane;

typedef struct rhino_xform {
    double xform[16];
} rhino_xform;

typedef struct rhino_circle {
    rhino_plane plane;
    double radius;
} rhino_circle;

typedef struct rhino_arc {
    rhino_plane plane;
    double radius;
    rhino_interval angle;
} rhino_arc;

typedef struct rhino_ellipse {
    rhino_plane plane;
    double radius1;
    double radius2;
} rhino_ellipse;

typedef struct rhino_sphere {
    rhino_plane plane;
    double radius;
} rhino_sphere;

typedef struct rhino_cylinder {
    rhino_circle circle;
    double height1;
    double height2;
} rhino_cylinder;

// --- [MESHING]

typedef struct rhino_mesh_parameters {
    double tolerance;
    double relative_tolerance;
    double minimum_tolerance;
    double minimum_edge_length;
    double maximum_edge_length;
    double grid_aspect_ratio;
    double grid_angle;
    double grid_amplification;
    double refine_angle;
    int32_t grid_min_count;
    int32_t grid_max_count;
    uint32_t texture_range;
    uint32_t subd_density;
    uint8_t subd_location;
    bool subd_absolute;
    bool jagged_seams;
    bool refine;
    bool simple_planes;
    bool compute_curvature;
    bool closed_object_post_process;
    bool double_precision;
} rhino_mesh_parameters;

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
