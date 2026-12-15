#pragma once

#include <stdint.h>

#include "rhino/values/errors.h"
#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_glyph_mesh_metrics {
    double boundary_area;
    double triangle_area;
    uint32_t errors;
    uint32_t warnings;
} rasm_rhino_glyph_mesh_metrics;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_text_mesh_create(const void* font, rasm_rhino_text text, double height, double tolerance, void* mesh, rasm_rhino_glyph_mesh_metrics* metrics);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
