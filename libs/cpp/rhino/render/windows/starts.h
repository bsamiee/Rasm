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

typedef enum rasm_rhino_render_region_output : uint32_t {
    rasm_rhino_render_region_output_window,
    rasm_rhino_render_region_output_viewport,
    rasm_rhino_render_region_output_enlarged
} rasm_rhino_render_region_output;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_render_request {
    rasm_rhino_uuid renderer;
    rasm_rhino_region area;
    uint32_t view;
    rasm_rhino_render_region_output output;
    bool preview;
    bool scripted;
    uint8_t reserved[2];
} rasm_rhino_render_request;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_render_start(uint32_t document, const rasm_rhino_render_request* request, uint32_t* command_result);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
