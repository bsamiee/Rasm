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

// --- [FILTERS]

typedef uint32_t rasm_rhino_pick_style;

typedef uint32_t rasm_rhino_pick_mode;

typedef enum __attribute__((flag_enum)) rasm_rhino_pick_flags : uint32_t {
    rasm_rhino_pick_flags_none = 0U,
    rasm_rhino_pick_flags_sub_object_selection = 1U << 0U,
    rasm_rhino_pick_flags_pick_groups = 1U << 1U,
    rasm_rhino_pick_flags_ignore_selection = 1U << 2U,
    rasm_rhino_pick_flags_ignore_layer_locking = 1U << 3U,
    rasm_rhino_pick_flags_ignore_layer_visibility = 1U << 4U
} rasm_rhino_pick_flags;

// --- [CHOICES]

typedef enum rasm_rhino_choice_kind : uint32_t { rasm_rhino_choice_kind_one, rasm_rhino_choice_kind_only, rasm_rhino_choice_kind_all, rasm_rhino_choice_kind_other_selection } rasm_rhino_choice_kind;

// --- [MODELS] --------------------------------------------------------------------------

// --- [FILTERS]

typedef struct rasm_rhino_pick_filter_event {
    uint32_t* accepted;
    uint32_t object;
    rasm_rhino_object_type object_type;
    uint32_t view;
    rasm_rhino_pick_style style;
    rasm_rhino_pick_mode mode;
    rasm_rhino_pick_flags flags;
} rasm_rhino_pick_filter_event;

typedef struct rasm_rhino_pick_filter {
    uint32_t attributes;
    rasm_rhino_object_type types;
    const rasm_rhino_uuid* _Nullable ids;
    size_t id_count;
    const rasm_rhino_pick_style* _Nullable styles;
    size_t style_count;
} rasm_rhino_pick_filter;

typedef struct rasm_rhino_pick_filter_callbacks {
    rasm_rhino_status (*_Nullable on)(void* _Nullable context, const rasm_rhino_pick_filter_event* event);
    void (*_Nullable released)(void* _Nullable context);
    void* _Nullable context;
} rasm_rhino_pick_filter_callbacks;

// --- [CHOICES]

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
