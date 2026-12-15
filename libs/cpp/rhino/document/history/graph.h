#pragma once

#include <stdint.h>

#include "rhino/values/errors.h"
#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rasm_rhino_history_action : uint32_t { rasm_rhino_history_action_command, rasm_rhino_history_action_drag } rasm_rhino_history_action;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_history_relation {
    bool missing_antecedents;
    bool descendant;
    bool antecedent;
    uint8_t reserved;
} rasm_rhino_history_relation;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_history_relation_read(rasm_rhino_object object, rasm_rhino_uuid other, rasm_rhino_history_relation* relation);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_history_breaks_count(bool resets, int32_t* count);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_history_breaks_report(uint32_t document, rasm_rhino_history_action action, rasm_rhino_uuid command);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_history_replay(uint32_t document);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_history_result_update(void* results, int32_t index, const void* geometry);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
