#pragma once

#include <stdint.h>

#include "rhino/values/errors.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((flag_enum)) rasm_rhino_frame_push_flags : uint32_t {
    rasm_rhino_frame_push_flags_none = 0U,
    rasm_rhino_frame_push_flags_clears_depth = 1U << 0U,
    rasm_rhino_frame_push_flags_saves_attributes = 1U << 1U,
    rasm_rhino_frame_push_flags_saves_back_buffer = 1U << 2U,
    rasm_rhino_frame_push_flags_disables_color_write = 1U << 3U,
    rasm_rhino_frame_push_flags_clears_depth_in_place = 1U << 4U
} rasm_rhino_frame_push_flags;

typedef enum rasm_rhino_frame_scope_kind : uint32_t { rasm_rhino_frame_scope_kind_projection, rasm_rhino_frame_scope_kind_nested, rasm_rhino_frame_scope_kind_captured } rasm_rhino_frame_scope_kind;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_frame_projection {
    const void* _Nullable projection;
    const void* _Nullable lights;
    rasm_rhino_frame_push_flags flags;
    uint32_t reserved;
} rasm_rhino_frame_projection;

typedef struct rasm_rhino_frame_nested {
    const void* _Nullable attributes;
    uint32_t channels;
    int32_t level;
    bool active;
    uint8_t reserved[7];
} rasm_rhino_frame_nested;

typedef union rasm_rhino_frame_scope_data {
    rasm_rhino_frame_projection projection;
    rasm_rhino_frame_nested nested;
    const void* captured;
} rasm_rhino_frame_scope_data;

typedef struct rasm_rhino_frame_scope {
    rasm_rhino_frame_scope_kind kind;
    uint32_t reserved;
    rasm_rhino_frame_scope_data data;
} rasm_rhino_frame_scope;

// --- [SERVICES] ------------------------------------------------------------------------

typedef struct rasm_rhino_prior_frame rasm_rhino_prior_frame;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_frame_push(void* pipeline, const rasm_rhino_frame_scope* scope, rasm_rhino_prior_frame* _Nullable* _Nonnull prior);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_frame_pop(void* pipeline, rasm_rhino_prior_frame* _Nullable prior);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
