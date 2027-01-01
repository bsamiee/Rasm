#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/buffers.h"
#include "rhino/errors.h"
#include "rhino/geometry.h"
#include "rhino/identities.h"
#include "rhino/pixels.h"
#include "rhino/sdk.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct rhino_pick_location {
    rhino_point point;
    double curve_parameter;
    rhino_point2d surface_parameter;
    int32_t trim_index;
    uint32_t reserved;
} rhino_pick_location;

// --- [FILTERS]

typedef uint32_t rhino_pick_style;
typedef uint32_t rhino_pick_mode;

typedef enum __attribute__((flag_enum)) rhino_pick_flags : uint32_t {
    rhino_pick_flags_none = 0U,
    rhino_pick_flags_sub_object_selection = 1U << 0U,
    rhino_pick_flags_pick_groups = 1U << 1U,
    rhino_pick_flags_ignore_selection = 1U << 2U,
    rhino_pick_flags_ignore_layer_locking = 1U << 3U,
    rhino_pick_flags_ignore_layer_visibility = 1U << 4U
} rhino_pick_flags;

typedef struct rhino_pick_filter_event {
    uint32_t* accepted;
    uint32_t object;
    rhino_object_type object_type;
    uint32_t view;
    rhino_pick_style style;
    rhino_pick_mode mode;
    rhino_pick_flags flags;
} rhino_pick_filter_event;

typedef struct rhino_pick_filter {
    uint32_t attributes;
    rhino_object_type types;
    const rhino_uuid* _Nullable ids;
    size_t id_count;
    const rhino_pick_style* _Nullable styles;
    size_t style_count;
} rhino_pick_filter;

typedef struct rhino_pick_filter_callbacks {
    rhino_status (*_Nullable on)(void* _Nullable context, const rhino_pick_filter_event* event);
    void (*_Nullable released)(void* _Nullable context);
    void* _Nullable context;
} rhino_pick_filter_callbacks;

// --- [CHOICES]

typedef enum rhino_choice_kind : uint32_t { rhino_choice_kind_one, rhino_choice_kind_only, rhino_choice_kind_all, rhino_choice_kind_other_selection } rhino_choice_kind;

typedef struct rhino_choice_request {
    const rhino_object_component* candidates;
    size_t count;
    rhino_screen_point at;
    uint32_t view;
    int32_t preferred;
    bool offers_all;
    uint8_t reserved[7];
} rhino_choice_request;

typedef struct rhino_choice {
    rhino_choice_kind kind;
    int32_t index;
} rhino_choice;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rhino_status rhino_pick_location_read(const CRhinoObjRef* reference, rhino_pick_location* location);

[[gnu::nothrow]] rhino_status rhino_pick_location_set(CRhinoObjRef* reference, const rhino_pick_location* location, rhino_uuid viewport);

[[gnu::nothrow]] rhino_status rhino_visible_objects_read(uint32_t view, const rhino_region* _Nullable region, rhino_rows ids);

[[gnu::nothrow]] rhino_status rhino_screen_hits_read(uint32_t view, const rhino_screen_point* points, rhino_object_component* hits, size_t count);

[[gnu::nothrow]] rhino_status rhino_pick_filter_register(rhino_session* session, const rhino_pick_filter* filter, rhino_pick_filter_callbacks callbacks, rhino_handle* handle);

[[gnu::nothrow]] rhino_status rhino_object_choose(const rhino_choice_request* request, rhino_choice* choice);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
