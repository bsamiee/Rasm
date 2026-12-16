#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/values/errors.h"
#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rasm_rhino_path_fill_kind : uint32_t {
    rasm_rhino_path_fill_kind_none,
    rasm_rhino_path_fill_kind_color,
    rasm_rhino_path_fill_kind_gradient,
    rasm_rhino_path_fill_kind_texture
} rasm_rhino_path_fill_kind;

typedef enum rasm_rhino_drawing_kind : uint32_t { rasm_rhino_drawing_kind_bitmap, rasm_rhino_drawing_kind_path } rasm_rhino_drawing_kind;

typedef enum rasm_rhino_preview_kind : uint32_t {
    rasm_rhino_preview_kind_zebra,
    rasm_rhino_preview_kind_curvature,
    rasm_rhino_preview_kind_draft_angle,
    rasm_rhino_preview_kind_silhouette,
    rasm_rhino_preview_kind_technical_wires
} rasm_rhino_preview_kind;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_path_segment {
    rasm_rhino_vector2d points[3];
    uint32_t point_count;
    bool starts;
    bool closes;
    uint8_t reserved[2];
} rasm_rhino_path_segment;

typedef struct rasm_rhino_pen {
    const float* _Nullable pattern;
    size_t pattern_count;
    rasm_rhino_color color;
    rasm_rhino_color halo;
    uint32_t cap;
    uint32_t join;
    uint32_t thickness_space;
    float pattern_offset;
    float pattern_scale;
    float thickness;
    float taper_position;
    float taper_thickness;
    float end_thickness;
    float halo_thickness;
    bool pattern_by_segment;
    bool pattern_autoscale;
    bool pattern_world_lengths;
    uint8_t reserved[5];
} rasm_rhino_pen;

typedef struct rasm_rhino_path_gradient {
    const rasm_rhino_color* colors;
    const float* stops;
    size_t count;
    rasm_rhino_vector2d from;
    rasm_rhino_vector2d to;
    float repeat;
    bool radial;
    uint8_t reserved[3];
} rasm_rhino_path_gradient;

typedef struct rasm_rhino_path_texture {
    rasm_rhino_xform placement;
    rasm_rhino_handle bitmap;
    float opacity;
} rasm_rhino_path_texture;

typedef union rasm_rhino_path_fill_data {
    rasm_rhino_color color;
    rasm_rhino_path_gradient gradient;
    rasm_rhino_path_texture texture;
} rasm_rhino_path_fill_data;

typedef struct rasm_rhino_path_fill {
    rasm_rhino_path_fill_kind kind;
    uint32_t reserved;
    rasm_rhino_path_fill_data data;
} rasm_rhino_path_fill;

typedef struct rasm_rhino_path_drawing {
    const rasm_rhino_path_segment* segments;
    size_t count;
    const rasm_rhino_pen* _Nullable stroke;
    rasm_rhino_path_fill fill;
} rasm_rhino_path_drawing;

typedef union rasm_rhino_drawing_data {
    rasm_rhino_pixels bitmap;
    rasm_rhino_path_drawing path;
} rasm_rhino_drawing_data;

typedef struct rasm_rhino_drawing {
    rasm_rhino_drawing_kind kind;
    uint32_t reserved;
    rasm_rhino_drawing_data data;
} rasm_rhino_drawing;

typedef struct rasm_rhino_zebra_preview {
    int32_t thickness;
    rasm_rhino_color stripe;
    bool vertical;
    bool isocurves;
    uint16_t reserved;
} rasm_rhino_zebra_preview;

typedef struct rasm_rhino_curvature_preview {
    rasm_rhino_interval gaussian;
    rasm_rhino_interval mean;
    rasm_rhino_interval minimum_radius;
    rasm_rhino_interval maximum_radius;
    int32_t style;
    bool isocurves;
    uint8_t reserved[3];
} rasm_rhino_curvature_preview;

typedef struct rasm_rhino_draft_angle_preview {
    rasm_rhino_interval degrees;
    rasm_rhino_vector up;
    bool isocurves;
    uint8_t reserved[7];
} rasm_rhino_draft_angle_preview;

typedef struct rasm_rhino_silhouette_preview {
    float thickness;
    uint32_t pattern;
} rasm_rhino_silhouette_preview;

typedef struct rasm_rhino_technical_preview {
    float border;
    float silhouette;
    float crease;
} rasm_rhino_technical_preview;

typedef union rasm_rhino_preview_data {
    rasm_rhino_zebra_preview zebra;
    rasm_rhino_curvature_preview curvature;
    rasm_rhino_draft_angle_preview draft_angle;
    rasm_rhino_silhouette_preview silhouette;
    rasm_rhino_technical_preview technical_wires;
} rasm_rhino_preview_data;

typedef struct rasm_rhino_preview {
    const void* _Nullable geometry;
    const rasm_rhino_mesh_parameters* _Nullable mesh_parameters;
    rasm_rhino_object object;
    rasm_rhino_color color;
    rasm_rhino_preview_kind kind;
    uint32_t reserved;
    rasm_rhino_preview_data data;
} rasm_rhino_preview;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_preview_draw(void* pipeline, const rasm_rhino_preview* preview);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
