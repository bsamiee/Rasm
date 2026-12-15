#pragma once

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef uint32_t rasm_rhino_object_type;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_uuid {
    uint32_t data1;
    uint16_t data2;
    uint16_t data3;
    uint8_t data4[8];
} rasm_rhino_uuid;

typedef struct rasm_rhino_object {
    uint32_t document;
    rasm_rhino_uuid id;
} rasm_rhino_object;

typedef struct rasm_rhino_component_index {
    int32_t type;
    int32_t index;
} rasm_rhino_component_index;

typedef struct rasm_rhino_object_component {
    rasm_rhino_object object;
    rasm_rhino_component_index component;
} rasm_rhino_object_component;

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
