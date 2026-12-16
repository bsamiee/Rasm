#pragma once

#include <stdbool.h>
#include <stdint.h>

#include "rhino/values/errors.h"
#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_typeface {
    rasm_rhino_text family;
    uint32_t weight;
    uint32_t style;
    uint32_t stretch;
    bool underlined;
    bool strikeout;
    uint8_t reserved[2];
} rasm_rhino_typeface;

typedef struct rasm_rhino_glyph_mesh_metrics {
    double boundary_area;
    double triangle_area;
    uint32_t errors;
    uint32_t warnings;
} rasm_rhino_glyph_mesh_metrics;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_text_mesh_create(const rasm_rhino_typeface* font, rasm_rhino_text text, double height, double tolerance, void* mesh, rasm_rhino_glyph_mesh_metrics* metrics);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_missing_fonts_read(uint32_t document, uint32_t* missing, rasm_rhino_rows names);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_dimension_layer_read(uint32_t document, rasm_rhino_uuid* layer);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_dimension_layer_set(uint32_t document, rasm_rhino_uuid layer);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
