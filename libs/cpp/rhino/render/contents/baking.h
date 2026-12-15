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

typedef enum rasm_rhino_bake_state : uint32_t { rasm_rhino_bake_state_written, rasm_rhino_bake_state_submitted, rasm_rhino_bake_state_canceled } rasm_rhino_bake_state;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_bake_surface {
    const uint32_t* _Nullable ancestors;
    const void* _Nullable material;
    size_t ancestor_count;
    uint32_t document;
    uint32_t object;
} rasm_rhino_bake_surface;

typedef struct rasm_rhino_bake_request {
    rasm_rhino_bake_surface surface;
    uint32_t channel;
    int32_t width;
    int32_t height;
    bool front;
    bool asynchronous;
    bool allow_cancel;
    uint8_t reserved;
} rasm_rhino_bake_request;

typedef struct rasm_rhino_bake_need {
    bool needed;
    bool double_sided;
} rasm_rhino_bake_need;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_texture_bake_need_read(const rasm_rhino_bake_surface* surface, uint32_t functions, rasm_rhino_uuid renderer, rasm_rhino_bake_need* need);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_texture_bake(const rasm_rhino_bake_request* request, rasm_rhino_rows filename, rasm_rhino_bake_state* state);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
