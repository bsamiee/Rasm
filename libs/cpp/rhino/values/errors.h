#pragma once

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [ERRORS] --------------------------------------------------------------------------

typedef enum rasm_rhino_status : uint32_t {
    rasm_rhino_status_done,
    rasm_rhino_status_declined,
    rasm_rhino_status_missing,
    rasm_rhino_status_invalid,
    rasm_rhino_status_out_of_range,
    rasm_rhino_status_mismatched,
    rasm_rhino_status_circular,
    rasm_rhino_status_unsupported,
    rasm_rhino_status_out_of_memory,
    rasm_rhino_status_failed
} rasm_rhino_status;

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
