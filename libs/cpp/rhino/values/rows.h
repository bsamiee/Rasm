#pragma once

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_rows {
    void* _Nullable context;
    void (*receive)(void* _Nullable context, const void* _Nullable rows, size_t count);
} rasm_rhino_rows;

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
