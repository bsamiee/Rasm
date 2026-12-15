#pragma once

#include <stdint.h>

#include "rhino/values/records.h"
#include "rhino/viewport/drawings/paths.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rasm_rhino_drawing_kind : uint32_t { rasm_rhino_drawing_kind_bitmap, rasm_rhino_drawing_kind_path } rasm_rhino_drawing_kind;

// --- [MODELS] --------------------------------------------------------------------------

typedef union rasm_rhino_drawing_data {
    rasm_rhino_pixels bitmap;
    rasm_rhino_path_drawing path;
} rasm_rhino_drawing_data;

typedef struct rasm_rhino_drawing {
    rasm_rhino_drawing_kind kind;
    uint32_t reserved;
    rasm_rhino_drawing_data data;
} rasm_rhino_drawing;

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
