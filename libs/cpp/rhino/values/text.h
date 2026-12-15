#pragma once

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_text {
    const uint16_t* _Nullable units;
    size_t count;
} rasm_rhino_text;

typedef struct rasm_rhino_text_pair {
    rasm_rhino_text key;
    rasm_rhino_text value;
} rasm_rhino_text_pair;

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
