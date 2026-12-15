#pragma once

#include <stdint.h>

#include "rhino/values/errors.h"
#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rasm_rhino_preview_kind : uint32_t {
    rasm_rhino_preview_kind_zebra,
    rasm_rhino_preview_kind_curvature,
    rasm_rhino_preview_kind_draft_angle,
    rasm_rhino_preview_kind_silhouette,
    rasm_rhino_preview_kind_technical_wires
} rasm_rhino_preview_kind;

// --- [MODELS] --------------------------------------------------------------------------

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
    const void* _Nullable mesh_parameters;
    rasm_rhino_object object;
    rasm_rhino_color color;
    rasm_rhino_preview_kind kind;
    rasm_rhino_preview_data data;
} rasm_rhino_preview;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_preview_draw(void* pipeline, const rasm_rhino_preview* preview);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
