#pragma once

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_range {
    uint32_t first;
    uint32_t count;
} rasm_rhino_range;

typedef struct rasm_rhino_handle {
    uint32_t index;
    uint32_t generation;
    uint32_t pool;
} rasm_rhino_handle;

// --- [SERVICES] ------------------------------------------------------------------------

typedef struct rasm_rhino_session rasm_rhino_session;

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
