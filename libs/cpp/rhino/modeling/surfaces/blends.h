#pragma once

#include <stdint.h>

#include "rhino/values/errors.h"
#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rasm_rhino_multi_blend_center_kind : uint32_t {
    rasm_rhino_multi_blend_center_kind_automatic,
    rasm_rhino_multi_blend_center_kind_center,
    rasm_rhino_multi_blend_center_kind_center_and_normal
} rasm_rhino_multi_blend_center_kind;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_multi_blend {
    double tolerance;
    int32_t spans;
    int32_t continuity;
    rasm_rhino_multi_blend_center_kind kind;
    uint32_t reserved;
    rasm_rhino_point center;
    rasm_rhino_vector normal;
} rasm_rhino_multi_blend;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_multi_blend_create(const void* boundaries, const rasm_rhino_multi_blend* blend, void* surfaces);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
