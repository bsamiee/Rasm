#pragma once

#include <stdint.h>

#include "rhino/interactive/lists/motions.h"
#include "rhino/values/errors.h"
#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_snap {
    rasm_rhino_point point;
    rasm_rhino_point near_point;
    rasm_rhino_object_component on;
    rasm_rhino_object_component across;
    rasm_rhino_object_component edge;
    rasm_rhino_line locked;
    rasm_rhino_line elevator;
    double parameter;
    double near_parameter;
    double edge_parameter;
    uint32_t mode;
    uint32_t secondary;
    int32_t trim;
    int32_t added_point;
    int32_t smart_point;
    rasm_rhino_inference_flags inference;
    bool construction;
    bool inferred;
    bool tab_locked;
    bool elevating;
    uint8_t reserved[4];
} rasm_rhino_snap;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_snap_read(void* getter, rasm_rhino_snap* snap);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
