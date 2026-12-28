#pragma once

#include <stddef.h>

#include "bake.h"
#include "design.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "library.h"
#include "program.h"
#include "stage.h"
#include "texel.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [OPERATIONS] ----------------------------------------------------------------------

#define MATERIAL_PROGRAM_OPERATIONS(OPERATION) \
    OPERATION(program_graph_read, const material_graph* _Nonnull, (const material_program* program)) \
    OPERATION(program_sample, \
        material_status, \
        (material_program * program, const packed_float3* points, size_t count, float footprint, material_property property, packed_float4* values, const material_error* _Nullable* _Nullable error), \
        MEANING("Samples isolated metric points. Fields that need a raster domain or measured relief take a material_bake")) \
    OPERATION(program_destroy, void, (material_program* _Nullable program))

MATERIAL_PROGRAM_OPERATIONS(MATERIAL_DECLARATION)

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
