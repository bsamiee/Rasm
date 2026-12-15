#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/values/errors.h"
#include "rhino/values/objects.h"
#include "rhino/values/pixels.h"
#include "rhino/values/rows.h"
#include "rhino/values/text.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_layer_look {
    rasm_rhino_color color;
    int32_t linetype_index;
    bool visible;
    uint8_t reserved[3];
} rasm_rhino_layer_look;

typedef struct rasm_rhino_linked_layer {
    rasm_rhino_uuid id;
    rasm_rhino_layer_look authored;
    rasm_rhino_layer_look current;
} rasm_rhino_linked_layer;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_linked_layers_read(uint32_t document, rasm_rhino_uuid definition, const rasm_rhino_uuid* _Nullable nested, size_t count, rasm_rhino_rows layers);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_block_keep(uint32_t document, rasm_rhino_uuid definition, const rasm_rhino_text* _Nullable name);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
