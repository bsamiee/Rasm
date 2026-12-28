#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/errors.h"
#include "rhino/geometry.h"
#include "rhino/identities.h"
#include "rhino/pixels.h"
#include "rhino/sdk.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

// --- [DRAWINGS]

typedef struct rhino_path_segment {
    rhino_vector2d points[3];
    uint32_t point_count;
    bool starts;
    bool closes;
    uint8_t reserved[2];
} rhino_path_segment;

typedef struct rhino_pen {
    const float* _Nullable pattern;
    size_t pattern_count;
    rhino_color color;
    rhino_color halo;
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
} rhino_pen;

typedef struct rhino_path_gradient {
    const rhino_color* colors;
    const float* stops;
    size_t count;
    rhino_vector2d from;
    rhino_vector2d to;
    float repeat;
    bool radial;
    uint8_t reserved[3];
} rhino_path_gradient;

typedef struct rhino_path_texture {
    rhino_xform placement;
    rhino_handle bitmap;
    float opacity;
} rhino_path_texture;

typedef enum rhino_path_fill_kind : uint32_t { rhino_path_fill_kind_none, rhino_path_fill_kind_color, rhino_path_fill_kind_gradient, rhino_path_fill_kind_texture } rhino_path_fill_kind;

typedef union rhino_path_fill_data {
    rhino_color color;
    rhino_path_gradient gradient;
    rhino_path_texture texture;
} rhino_path_fill_data;

typedef struct rhino_path_fill {
    rhino_path_fill_kind kind;
    uint32_t reserved;
    rhino_path_fill_data data;
} rhino_path_fill;

typedef struct rhino_path_drawing {
    const rhino_path_segment* segments;
    size_t count;
    const rhino_pen* _Nullable stroke;
    rhino_path_fill fill;
} rhino_path_drawing;

typedef enum rhino_drawing_kind : uint32_t { rhino_drawing_kind_bitmap, rhino_drawing_kind_path } rhino_drawing_kind;

typedef union rhino_drawing_data {
    rhino_pixels bitmap;
    rhino_path_drawing path;
} rhino_drawing_data;

typedef struct rhino_drawing {
    rhino_drawing_kind kind;
    uint32_t reserved;
    rhino_drawing_data data;
} rhino_drawing;

// --- [PREVIEWS]

typedef enum rhino_preview_kind : uint32_t {
    rhino_preview_kind_zebra,
    rhino_preview_kind_curvature,
    rhino_preview_kind_draft_angle,
    rhino_preview_kind_silhouette,
    rhino_preview_kind_technical_wires,
    rhino_preview_kind_annotation
} rhino_preview_kind;

typedef struct rhino_zebra_preview {
    int32_t thickness;
    rhino_color stripe;
    bool vertical;
    bool isocurves;
    uint16_t reserved;
} rhino_zebra_preview;

typedef struct rhino_curvature_preview {
    rhino_interval gaussian;
    rhino_interval mean;
    rhino_interval minimum_radius;
    rhino_interval maximum_radius;
    int32_t style;
    bool isocurves;
    uint8_t reserved[3];
} rhino_curvature_preview;

typedef struct rhino_draft_angle_preview {
    rhino_interval degrees;
    rhino_vector up;
    bool isocurves;
    uint8_t reserved[7];
} rhino_draft_angle_preview;

typedef struct rhino_silhouette_preview {
    float thickness;
    uint32_t pattern;
} rhino_silhouette_preview;

typedef struct rhino_technical_preview {
    float border;
    float silhouette;
    float crease;
} rhino_technical_preview;

typedef struct rhino_annotation_preview {
    double height;
    float thickness;
    uint8_t reserved[4];
} rhino_annotation_preview;

typedef union rhino_preview_data {
    rhino_zebra_preview zebra;
    rhino_curvature_preview curvature;
    rhino_draft_angle_preview draft_angle;
    rhino_silhouette_preview silhouette;
    rhino_technical_preview technical_wires;
    rhino_annotation_preview annotation;
} rhino_preview_data;

typedef struct rhino_preview {
    const ON_Geometry* _Nullable geometry;
    const ON_MeshParameters* _Nullable mesh_parameters;
    rhino_object object;
    rhino_color color;
    rhino_preview_kind kind;
    uint32_t reserved;
    rhino_preview_data data;
} rhino_preview;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rhino_status rhino_drawing_add(rhino_session* session, const rhino_drawing* drawing, rhino_handle* handle);

[[gnu::nothrow]] rhino_status rhino_drawing_draw(rhino_session* session, CRhinoDisplayPipeline* pipeline, rhino_handle handle, rhino_region destination);

[[gnu::nothrow]] rhino_status rhino_preview_draw(CRhinoDisplayPipeline* pipeline, const rhino_preview* preview);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
