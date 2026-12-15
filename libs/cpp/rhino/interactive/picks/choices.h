#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/values/errors.h"
#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rasm_rhino_choice_kind : uint32_t { rasm_rhino_choice_kind_one, rasm_rhino_choice_kind_only, rasm_rhino_choice_kind_all, rasm_rhino_choice_kind_other_selection } rasm_rhino_choice_kind;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_choice_request {
    const rasm_rhino_object_component* candidates;
    size_t count;
    rasm_rhino_screen_point at;
    uint32_t view;
    int32_t preferred;
    bool offers_all;
    uint8_t reserved[7];
} rasm_rhino_choice_request;

typedef struct rasm_rhino_choice {
    rasm_rhino_choice_kind kind;
    int32_t index;
} rasm_rhino_choice;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_object_choose(const rasm_rhino_choice_request* request, rasm_rhino_choice* choice);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
