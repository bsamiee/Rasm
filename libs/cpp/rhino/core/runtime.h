#pragma once

#include <stdint.h>

#ifdef __cplusplus
#define RASM_RHINO_BEGIN \
    extern "C" { \
    _Pragma("GCC visibility push(default)") _Pragma("clang assume_nonnull begin")
#define RASM_RHINO_END \
    _Pragma("clang assume_nonnull end") _Pragma("GCC visibility pop") \
    }
#else
#define RASM_RHINO_BEGIN _Pragma("GCC visibility push(default)") _Pragma("clang assume_nonnull begin")
#define RASM_RHINO_END _Pragma("clang assume_nonnull end") _Pragma("GCC visibility pop")
#endif

RASM_RHINO_BEGIN

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_uuid {
    uint32_t data1;
    uint16_t data2;
    uint16_t data3;
    uint8_t data4[8];
} rasm_rhino_uuid;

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

typedef struct rasm_rhino_xform {
    double xform[16];
} rasm_rhino_xform;

typedef struct rasm_rhino_color {
    uint32_t argb;
} rasm_rhino_color;

typedef struct rasm_rhino_object {
    uint32_t document;
    rasm_rhino_uuid id;
} rasm_rhino_object;

typedef struct rasm_rhino_range {
    uint32_t first;
    uint32_t count;
} rasm_rhino_range;

typedef struct rasm_rhino_handle {
    uint32_t index;
    uint32_t generation;
    uint32_t pool;
#ifdef __cplusplus
    constexpr auto operator==(const rasm_rhino_handle&) const noexcept -> bool = default;
#endif
} rasm_rhino_handle;

// --- [ERRORS] --------------------------------------------------------------------------

typedef enum rasm_rhino_status : uint32_t {
    rasm_rhino_status_done,
    rasm_rhino_status_declined,
    rasm_rhino_status_missing,
    rasm_rhino_status_invalid,
    rasm_rhino_status_out_of_range,
    rasm_rhino_status_mismatched,
    rasm_rhino_status_unsupported,
    rasm_rhino_status_out_of_memory,
    rasm_rhino_status_failed,
} rasm_rhino_status;

// --- [SERVICES] ------------------------------------------------------------------------

typedef struct rasm_rhino_session rasm_rhino_session;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_open(uint64_t interface_digest, rasm_rhino_uuid product, rasm_rhino_session* _Nullable* _Nonnull session);

[[gnu::nothrow]] void rasm_rhino_close(rasm_rhino_session* _Nullable session);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_release(rasm_rhino_session* session, rasm_rhino_handle handle);

RASM_RHINO_END
