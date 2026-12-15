#pragma once

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_point {
    double x;
    double y;
    double z;
} rasm_rhino_point;

typedef struct rasm_rhino_vector {
    double x;
    double y;
    double z;
} rasm_rhino_vector;

typedef struct rasm_rhino_vector2d {
    double x;
    double y;
} rasm_rhino_vector2d;

typedef struct rasm_rhino_interval {
    double t0;
    double t1;
} rasm_rhino_interval;

typedef struct rasm_rhino_bounding_box {
    rasm_rhino_point min;
    rasm_rhino_point max;
} rasm_rhino_bounding_box;

typedef struct rasm_rhino_line {
    rasm_rhino_point from;
    rasm_rhino_point to;
} rasm_rhino_line;

typedef struct rasm_rhino_plane {
    rasm_rhino_point origin;
    rasm_rhino_vector xaxis;
    rasm_rhino_vector yaxis;
    rasm_rhino_vector zaxis;
    double equation[4];
} rasm_rhino_plane;

typedef struct rasm_rhino_xform {
    double xform[16];
} rasm_rhino_xform;

typedef struct rasm_rhino_circle {
    rasm_rhino_plane plane;
    double radius;
} rasm_rhino_circle;

typedef struct rasm_rhino_arc {
    rasm_rhino_plane plane;
    double radius;
    rasm_rhino_interval angle;
} rasm_rhino_arc;

typedef struct rasm_rhino_ellipse {
    rasm_rhino_plane plane;
    double radius1;
    double radius2;
} rasm_rhino_ellipse;

typedef struct rasm_rhino_sphere {
    rasm_rhino_plane plane;
    double radius;
} rasm_rhino_sphere;

typedef struct rasm_rhino_cylinder {
    rasm_rhino_circle circle;
    double height1;
    double height2;
} rasm_rhino_cylinder;

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
