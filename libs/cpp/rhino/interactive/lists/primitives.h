#pragma once

#include <stdint.h>

#include "rhino/interactive/lists/scalars.h"
#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

// --- [RULERS]

typedef enum __attribute__((flag_enum)) rasm_rhino_ruler_flags : uint32_t {
    rasm_rhino_ruler_flags_none = 0U,
    rasm_rhino_ruler_flags_labels = 1U << 0U,
    rasm_rhino_ruler_flags_left = 1U << 1U,
    rasm_rhino_ruler_flags_right = 1U << 2U,
    rasm_rhino_ruler_flags_faces_normal = 1U << 3U,
    rasm_rhino_ruler_flags_faces_plane = 1U << 4U,
    rasm_rhino_ruler_flags_aligned_labels = 1U << 5U,
    rasm_rhino_ruler_flags_snaps = 1U << 6U
} rasm_rhino_ruler_flags;

// --- [PRIMITIVES]

typedef enum rasm_rhino_primitive_kind : uint32_t {
    rasm_rhino_primitive_kind_geometry,
    rasm_rhino_primitive_kind_point,
    rasm_rhino_primitive_kind_sector,
    rasm_rhino_primitive_kind_path,
    rasm_rhino_primitive_kind_ruler,
    rasm_rhino_primitive_kind_shape,
    rasm_rhino_primitive_kind_label,
    rasm_rhino_primitive_kind_image,
    rasm_rhino_primitive_kind_object
} rasm_rhino_primitive_kind;

typedef enum rasm_rhino_readout_kind : uint32_t { rasm_rhino_readout_kind_text, rasm_rhino_readout_kind_value, rasm_rhino_readout_kind_displacement } rasm_rhino_readout_kind;

typedef enum rasm_rhino_shape_kind : uint32_t { rasm_rhino_shape_kind_box, rasm_rhino_shape_kind_plane, rasm_rhino_shape_kind_ellipsoid, rasm_rhino_shape_kind_cylinder } rasm_rhino_shape_kind;

typedef enum __attribute__((flag_enum)) rasm_rhino_shape_flags : uint32_t {
    rasm_rhino_shape_flags_none = 0U,
    rasm_rhino_shape_flags_capped = 1U << 0U,
    rasm_rhino_shape_flags_normal_forward = 1U << 1U,
    rasm_rhino_shape_flags_normal_backward = 1U << 2U
} rasm_rhino_shape_flags;

typedef enum __attribute__((flag_enum)) rasm_rhino_path_flags : uint32_t {
    rasm_rhino_path_flags_none = 0U,
    rasm_rhino_path_flags_interpolated = 1U << 0U,
    rasm_rhino_path_flags_closed = 1U << 1U
} rasm_rhino_path_flags;

// --- [MODELS] --------------------------------------------------------------------------

#pragma clang diagnostic push
#pragma clang diagnostic error "-Wpadded"

// --- [RULERS]

typedef struct rasm_rhino_graduation {
    double step;
    rasm_rhino_range marks;
    uint32_t divisions;
    uint32_t format;
} rasm_rhino_graduation;

typedef struct rasm_rhino_ruler {
    rasm_rhino_plane plane;
    rasm_rhino_scalar drawn_from;
    rasm_rhino_scalar drawn_to;
    rasm_rhino_range graduations;
    double spacing;
    double major;
    double medium;
    double minor;
    uint32_t rail;
    uint32_t label_style;
    rasm_rhino_ruler_flags flags;
    uint32_t reserved;
} rasm_rhino_ruler;

// --- [PRIMITIVES]

typedef struct rasm_rhino_readout_run {
    rasm_rhino_scalar value;
    rasm_rhino_range text;
    uint32_t format;
    rasm_rhino_readout_kind kind;
} rasm_rhino_readout_run;

typedef struct rasm_rhino_sweep {
    rasm_rhino_interval horizontal;
    rasm_rhino_interval vertical;
    int32_t latitudes;
    int32_t longitudes;
    int32_t latitude_highlight;
    int32_t longitude_highlight;
} rasm_rhino_sweep;

typedef struct rasm_rhino_geometry_primitive {
    rasm_rhino_range texture;
    uint32_t geometry;
} rasm_rhino_geometry_primitive;

typedef struct rasm_rhino_sector {
    rasm_rhino_plane plane;
    rasm_rhino_place origin;
    rasm_rhino_scalar inner;
    rasm_rhino_scalar outer;
    rasm_rhino_scalar from;
    rasm_rhino_scalar to;
    rasm_rhino_arrow_type start_arrow;
    rasm_rhino_arrow_type end_arrow;
} rasm_rhino_sector;

typedef struct rasm_rhino_path {
    rasm_rhino_range places;
    rasm_rhino_range samples;
    rasm_rhino_range spans;
    int32_t degree;
    rasm_rhino_arrow_type start_arrow;
    rasm_rhino_arrow_type end_arrow;
    rasm_rhino_path_flags flags;
} rasm_rhino_path;

typedef struct rasm_rhino_shape {
    rasm_rhino_xform unit;
    rasm_rhino_sweep sweep;
    rasm_rhino_shape_kind kind;
    rasm_rhino_shape_flags flags;
} rasm_rhino_shape;

typedef struct rasm_rhino_label {
    rasm_rhino_place at;
    rasm_rhino_range readout;
    rasm_rhino_range along;
    rasm_rhino_vector2d offset;
    int32_t priority;
    rasm_rhino_text_horizontal_alignment horizontal;
    rasm_rhino_text_vertical_alignment vertical;
    uint8_t reserved[2];
} rasm_rhino_label;

typedef struct rasm_rhino_image {
    rasm_rhino_place at;
    rasm_rhino_scalar width;
    rasm_rhino_scalar height;
    rasm_rhino_handle image;
    uint32_t reserved;
} rasm_rhino_image;

typedef union rasm_rhino_primitive_data {
    rasm_rhino_geometry_primitive geometry;
    rasm_rhino_place point;
    rasm_rhino_sector sector;
    rasm_rhino_path path;
    rasm_rhino_ruler ruler;
    rasm_rhino_shape shape;
    rasm_rhino_label label;
    rasm_rhino_image image;
    rasm_rhino_uuid object;
} rasm_rhino_primitive_data;

typedef struct rasm_rhino_primitive {
    rasm_rhino_primitive_data data;
    rasm_rhino_range fill;
    rasm_rhino_primitive_kind kind;
    uint32_t reserved;
} rasm_rhino_primitive;

#pragma clang diagnostic pop

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
