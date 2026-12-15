#pragma once

#include <stdint.h>

#include "rhino/values/errors.h"
#include "rhino/values/objects.h"
#include "rhino/values/pixels.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((flag_enum)) rasm_rhino_overlay_features : uint32_t {
    rasm_rhino_overlay_features_points = 1U << 0U,
    rasm_rhino_overlay_features_lights = 1U << 1U,
    rasm_rhino_overlay_features_mesh_wires = 1U << 2U,
    rasm_rhino_overlay_features_isocurves = 1U << 3U,
    rasm_rhino_overlay_features_edges = 1U << 4U,
    rasm_rhino_overlay_features_text = 1U << 5U,
    rasm_rhino_overlay_features_curves = 1U << 6U,
    rasm_rhino_overlay_features_annotations = 1U << 7U,
    rasm_rhino_overlay_features_subd_wires = 1U << 8U,
    rasm_rhino_overlay_features_section_fill = 1U << 9U,
    rasm_rhino_overlay_features_section_boundary = 1U << 10U
} rasm_rhino_overlay_features;

typedef enum rasm_rhino_overlay_format : uint32_t { rasm_rhino_overlay_format_rgba, rasm_rhino_overlay_format_coverage } rasm_rhino_overlay_format;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_render_overlay {
    const void* view;
    rasm_rhino_uuid mode;
    uint32_t document;
    rasm_rhino_overlay_features features;
    rasm_rhino_overlay_format format;
    bool combines;
    uint8_t reserved[3];
} rasm_rhino_render_overlay;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_render_overlay_read(const rasm_rhino_render_overlay* overlay, const rasm_rhino_pixels* pixels);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
