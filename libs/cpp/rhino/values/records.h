#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef uint32_t rhino_object_type;

typedef uint32_t rhino_pixel_format;

typedef enum rhino_subd_location : uint8_t { rhino_subd_location_unset, rhino_subd_location_control_net, rhino_subd_location_surface } rhino_subd_location;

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
    rhino_subd_location subd_location;
    bool subd_absolute;
    bool jagged_seams;
    bool refine;
    bool simple_planes;
    bool compute_curvature;
    bool closed_object_post_process;
    bool double_precision;
} rhino_mesh_parameters;

// --- [OBJECTS]

typedef struct rhino_uuid {
    uint32_t data1;
    uint16_t data2;
    uint16_t data3;
    uint8_t data4[8];
} rhino_uuid;

typedef struct rhino_object {
    uint32_t document;
    rhino_uuid id;
} rhino_object;

typedef struct rhino_component_index {
    int32_t type;
    int32_t index;
} rhino_component_index;

typedef struct rhino_object_component {
    rhino_object object;
    rhino_component_index component;
} rhino_object_component;

// --- [TEXT]

typedef struct rhino_text {
    const uint16_t* _Nullable units;
    size_t count;
} rhino_text;

typedef struct rhino_text_pair {
    rhino_text key;
    rhino_text value;
} rhino_text_pair;

// --- [ARCHIVES]

typedef struct rhino_archive {
    const uint8_t* _Nullable data;
    size_t count;
    int32_t version;
    uint32_t opennurbs;
} rhino_archive;

// --- [PIXELS]

typedef struct rhino_color {
    uint32_t argb;
} rhino_color;

typedef struct rhino_screen_point {
    int32_t x;
    int32_t y;
} rhino_screen_point;

typedef struct rhino_region {
    int32_t x;
    int32_t y;
    int32_t width;
    int32_t height;
} rhino_region;

typedef struct rhino_pixels {
    void* _Nullable data;
    size_t length;
    size_t stride;
    rhino_region region;
    rhino_pixel_format format;
    uint32_t pixel_size;
    bool bottom_up;
    uint8_t reserved[7];
} rhino_pixels;

// --- [ROWS]

typedef struct rhino_rows {
    void* _Nullable context;
    void (*receive)(void* _Nullable context, const void* _Nullable rows, size_t count);
} rhino_rows;

// --- [CANCELLATION]

typedef struct rhino_cancellation {
    void* _Nullable context;
    bool (*_Nullable requested)(void* _Nullable context);
} rhino_cancellation;

// --- [HANDLES]

typedef struct rhino_range {
    uint32_t first;
    uint32_t count;
} rhino_range;

typedef struct rhino_handle {
    uint32_t index;
    uint32_t generation;
    uint32_t pool;
} rhino_handle;

// --- [SERVICES] ------------------------------------------------------------------------

typedef struct rhino_session rhino_session;

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
