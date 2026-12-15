#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/values/errors.h"
#include "rhino/values/objects.h"
#include "rhino/values/rows.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rasm_rhino_captive_change_kind : uint32_t {
    rasm_rhino_captive_change_kind_capture,
    rasm_rhino_captive_change_kind_release,
    rasm_rhino_captive_change_kind_show_grips
} rasm_rhino_captive_change_kind;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_captive_change {
    rasm_rhino_object control;
    const rasm_rhino_uuid* captives;
    size_t count;
    rasm_rhino_captive_change_kind kind;
    uint32_t reserved;
} rasm_rhino_captive_change;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_control_set(rasm_rhino_object object, const void* control, rasm_rhino_uuid* id);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_captives_read(rasm_rhino_object object, rasm_rhino_uuid* control, rasm_rhino_rows captives);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_captive_change_apply(const rasm_rhino_captive_change* change, rasm_rhino_rows changed);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
