#pragma once

#include <stdint.h>

#include "rhino/values/errors.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((flag_enum)) rasm_rhino_key_flags : uint32_t {
    rasm_rhino_key_flags_none = 0U,
    rasm_rhino_key_flags_shift = 1U << 0U,
    rasm_rhino_key_flags_command = 1U << 1U,
    rasm_rhino_key_flags_option = 1U << 2U,
    rasm_rhino_key_flags_control = 1U << 3U,
    rasm_rhino_key_flags_escape = 1U << 4U,
    rasm_rhino_key_flags_left_button = 1U << 5U,
    rasm_rhino_key_flags_right_button = 1U << 6U,
    rasm_rhino_key_flags_middle_button = 1U << 7U
} rasm_rhino_key_flags;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_held_keys_read(rasm_rhino_key_flags* keys);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
