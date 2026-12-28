#pragma once

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct rhino_point {
    double x;
    double y;
    double z;
} rhino_point;

typedef struct rhino_point2d {
    double x;
    double y;
} rhino_point2d;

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
    rhino_interval angle_radians;
} rhino_arc;

typedef struct rhino_sphere {
    rhino_plane plane;
    double radius;
} rhino_sphere;

typedef struct rhino_cylinder {
    rhino_circle circle;
    double height1;
    double height2;
} rhino_cylinder;

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
