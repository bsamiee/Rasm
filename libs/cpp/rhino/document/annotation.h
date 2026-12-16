#pragma once

#include <stdbool.h>
#include <stdint.h>

#include "rhino/values/buffers.h"
#include "rhino/values/errors.h"
#include "rhino/values/identities.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rhino_typeface {
    rhino_text family;
    uint32_t weight;
    uint32_t style;
    uint32_t stretch;
    bool underlined;
    bool strikeout;
    uint8_t reserved[2];
} rhino_typeface;

typedef struct rhino_glyph_mesh_metrics {
    double boundary_area;
    double triangle_area;
    uint32_t errors;
    uint32_t warnings;
} rhino_glyph_mesh_metrics;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rhino_status rhino_text_mesh_create(const rhino_typeface* font, rhino_text text, double height, double tolerance, void* mesh, rhino_glyph_mesh_metrics* metrics);

[[gnu::nothrow]] rhino_status rhino_missing_fonts_read(uint32_t document, uint32_t* missing, rhino_rows names);

[[gnu::nothrow]] rhino_status rhino_dimension_layer_read(uint32_t document, rhino_uuid* layer);

[[gnu::nothrow]] rhino_status rhino_dimension_layer_set(uint32_t document, rhino_uuid layer);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
