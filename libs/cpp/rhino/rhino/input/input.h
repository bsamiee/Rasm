#pragma once

#include <stdint.h>

#include "rhino/runtime/runtime.h"

RASM_RHINO_BEGIN

// --- [TYPES] ---------------------------------------------------------------------------

typedef uint32_t rasm_rhino_pick_style;

typedef uint32_t rasm_rhino_pick_mode;

typedef uint32_t rasm_rhino_object_type;

typedef enum __attribute__((flag_enum)) rasm_rhino_pick_flags : uint32_t {
    rasm_rhino_pick_flags_none = 0U,
    rasm_rhino_pick_flags_sub_object_selection = 1U << 0U,
    rasm_rhino_pick_flags_pick_groups = 1U << 1U,
} rasm_rhino_pick_flags;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_pick_filter_event {
    uint32_t* accepted;
    uint32_t object;
    rasm_rhino_object_type object_type;
    uint32_t view;
    rasm_rhino_pick_style style;
    rasm_rhino_pick_mode mode;
    rasm_rhino_pick_flags flags;
} rasm_rhino_pick_filter_event;

typedef struct rasm_rhino_pick_filter_callbacks {
    rasm_rhino_status (*on)(void* context, const rasm_rhino_pick_filter_event* event);
    void (*released)(void* context);
    void* context;
} rasm_rhino_pick_filter_callbacks;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_input_pick_filter_register(rasm_rhino_session* session, rasm_rhino_pick_filter_callbacks callbacks, rasm_rhino_handle* filter);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_input_list_drag(rasm_rhino_session* session, rasm_rhino_handle handle, uint32_t document);

RASM_RHINO_END
