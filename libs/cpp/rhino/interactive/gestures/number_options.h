#pragma once

#include <stdint.h>

#include "rhino/values/errors.h"
#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rasm_rhino_number_format : uint32_t {
    rasm_rhino_number_format_general,
    rasm_rhino_number_format_distance,
    rasm_rhino_number_format_degrees,
    rasm_rhino_number_format_radians
} rasm_rhino_number_format;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_number_option {
    rasm_rhino_text english;
    rasm_rhino_text localized;
    double* value;
    rasm_rhino_interval range;
    rasm_rhino_number_format format;
    uint32_t reserved;
} rasm_rhino_number_option;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_number_option_add(void* getter, const rasm_rhino_number_option* option, int32_t* index);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
