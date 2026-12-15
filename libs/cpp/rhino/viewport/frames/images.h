#pragma once

#include <stdint.h>

#include "rhino/values/errors.h"
#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rasm_rhino_frame_image_kind : uint32_t {
    rasm_rhino_frame_image_kind_depth,
    rasm_rhino_frame_image_kind_selection,
    rasm_rhino_frame_image_kind_wires_alpha,
    rasm_rhino_frame_image_kind_objects_alpha,
    rasm_rhino_frame_image_kind_wires,
    rasm_rhino_frame_image_kind_specular
} rasm_rhino_frame_image_kind;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_frame_image {
    const void* _Nullable attributes;
    rasm_rhino_frame_image_kind kind;
    int32_t width;
    int32_t height;
    int32_t scale;
    rasm_rhino_color mask;
    rasm_rhino_color background;
    bool inverts_depth;
    bool ignores_transparency;
    uint8_t reserved[6];
} rasm_rhino_frame_image;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_frame_image_read(void* pipeline, const rasm_rhino_frame_image* image, rasm_rhino_rows pixels);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
