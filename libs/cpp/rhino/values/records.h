#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef uint32_t rasm_rhino_object_type;

typedef uint32_t rasm_rhino_pixel_format;

typedef enum rasm_rhino_subd_location : uint8_t { rasm_rhino_subd_location_unset, rasm_rhino_subd_location_control_net, rasm_rhino_subd_location_surface } rasm_rhino_subd_location;

// --- [MODELS] --------------------------------------------------------------------------

// --- [GEOMETRY]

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

// --- [MESHING]

typedef struct rasm_rhino_mesh_parameters {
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
    rasm_rhino_subd_location subd_location;
    bool subd_absolute;
    bool jagged_seams;
    bool refine;
    bool simple_planes;
    bool compute_curvature;
    bool closed_object_post_process;
    bool double_precision;
} rasm_rhino_mesh_parameters;

// --- [OBJECTS]

typedef struct rasm_rhino_uuid {
    uint32_t data1;
    uint16_t data2;
    uint16_t data3;
    uint8_t data4[8];
} rasm_rhino_uuid;

typedef struct rasm_rhino_object {
    uint32_t document;
    rasm_rhino_uuid id;
} rasm_rhino_object;

typedef struct rasm_rhino_component_index {
    int32_t type;
    int32_t index;
} rasm_rhino_component_index;

typedef struct rasm_rhino_object_component {
    rasm_rhino_object object;
    rasm_rhino_component_index component;
} rasm_rhino_object_component;

// --- [TEXT]

typedef struct rasm_rhino_text {
    const uint16_t* _Nullable units;
    size_t count;
} rasm_rhino_text;

typedef struct rasm_rhino_text_pair {
    rasm_rhino_text key;
    rasm_rhino_text value;
} rasm_rhino_text_pair;

// --- [ARCHIVES]

typedef struct rasm_rhino_archive {
    const uint8_t* _Nullable data;
    size_t count;
    int32_t version;
    uint32_t opennurbs;
} rasm_rhino_archive;

// --- [PIXELS]

typedef struct rasm_rhino_color {
    uint32_t argb;
} rasm_rhino_color;

typedef struct rasm_rhino_screen_point {
    int32_t x;
    int32_t y;
} rasm_rhino_screen_point;

typedef struct rasm_rhino_region {
    int32_t x;
    int32_t y;
    int32_t width;
    int32_t height;
} rasm_rhino_region;

typedef struct rasm_rhino_pixels {
    void* _Nullable data;
    size_t length;
    size_t stride;
    rasm_rhino_region region;
    rasm_rhino_pixel_format format;
    uint32_t pixel_size;
    bool bottom_up;
    uint8_t reserved[7];
} rasm_rhino_pixels;

// --- [ROWS]

typedef struct rasm_rhino_rows {
    void* _Nullable context;
    void (*receive)(void* _Nullable context, const void* _Nullable rows, size_t count);
} rasm_rhino_rows;

// --- [CANCELLATION]

typedef struct rasm_rhino_cancellation {
    void* _Nullable context;
    bool (*_Nullable requested)(void* _Nullable context);
} rasm_rhino_cancellation;

// --- [HANDLES]

typedef struct rasm_rhino_range {
    uint32_t first;
    uint32_t count;
} rasm_rhino_range;

typedef struct rasm_rhino_handle {
    uint32_t index;
    uint32_t generation;
    uint32_t pool;
} rasm_rhino_handle;

// --- [SERVICES] ------------------------------------------------------------------------

typedef struct rasm_rhino_session rasm_rhino_session;

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
