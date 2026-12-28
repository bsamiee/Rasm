#pragma once

#include <stdint.h>

#include "rhino/values/errors.h"
#include "rhino/values/identities.h"
#include "rhino/values/pixels.h"
#include "windows.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((flag_enum)) rhino_overlay_features_flags : uint32_t {
    rhino_overlay_features_flags_none = 0U,
    rhino_overlay_features_flags_points = 1U << 0U,
    rhino_overlay_features_flags_lights = 1U << 1U,
    rhino_overlay_features_flags_mesh_wires = 1U << 2U,
    rhino_overlay_features_flags_isocurves = 1U << 3U,
    rhino_overlay_features_flags_edges = 1U << 4U,
    rhino_overlay_features_flags_text = 1U << 5U,
    rhino_overlay_features_flags_curves = 1U << 6U,
    rhino_overlay_features_flags_annotations = 1U << 7U,
    rhino_overlay_features_flags_subd_wires = 1U << 8U,
    rhino_overlay_features_flags_section_fill = 1U << 9U,
    rhino_overlay_features_flags_section_boundary = 1U << 10U
} rhino_overlay_features_flags;

typedef enum rhino_overlay_format : uint32_t { rhino_overlay_format_rgba, rhino_overlay_format_coverage, rhino_overlay_format_combined } rhino_overlay_format;

typedef struct rhino_render_overlay {
    rhino_render_view view;
    rhino_uuid mode;
    uint32_t document;
    rhino_overlay_features_flags features;
    rhino_overlay_format format;
    int32_t width;
    int32_t height;
    uint32_t reserved;
} rhino_render_overlay;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rhino_status rhino_render_overlay_read(const rhino_render_overlay* overlay, const rhino_pixels* pixels);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
