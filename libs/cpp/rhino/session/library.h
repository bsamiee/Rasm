#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/events/events.h"
#include "rhino/interactive/hosts/hosts.h"
#include "rhino/interactive/lists/pools.h"
#include "rhino/interactive/lists/styles.h"
#include "rhino/interactive/picks/filters.h"
#include "rhino/values/errors.h"
#include "rhino/values/records.h"
#include "rhino/viewport/drawings/bitmaps.h"
#include "rhino/viewport/pipelines/realtime.h"
#include "rhino/viewport/pipelines/registrations.h"
#include "rhino/viewport/pipelines/settings.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rasm_rhino_hold_kind : uint32_t {
    rasm_rhino_hold_kind_snapshot,
    rasm_rhino_hold_kind_history_recording,
    rasm_rhino_hold_kind_content_changes,
    rasm_rhino_hold_kind_main_loop
} rasm_rhino_hold_kind;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_content_hold {
    int32_t expected_changes;
    bool wait_cursor;
    uint8_t reserved[3];
} rasm_rhino_content_hold;

typedef union rasm_rhino_hold_data {
    uint32_t document;
    rasm_rhino_content_hold contents;
} rasm_rhino_hold_data;

typedef struct rasm_rhino_hold {
    rasm_rhino_hold_kind kind;
    rasm_rhino_hold_data data;
} rasm_rhino_hold;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LIBRARY]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_interface_verify(uint64_t digest);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_open(rasm_rhino_uuid product, rasm_rhino_session* _Nullable* _Nonnull session);

[[gnu::nothrow]] void rasm_rhino_close(rasm_rhino_session* _Nullable session);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_release(rasm_rhino_session* session, rasm_rhino_handle handle);

// --- [HOLDS]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_hold_add(rasm_rhino_session* session, const rasm_rhino_hold* hold, rasm_rhino_handle* handle);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_hold_restore(rasm_rhino_session* session, rasm_rhino_handle handle);

// --- [WATCHES]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_watch_register(rasm_rhino_session* session, const rasm_rhino_watch* watch, rasm_rhino_watch_callbacks callbacks, rasm_rhino_handle* handle);

// --- [DRAWINGS]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_drawing_add(rasm_rhino_session* session, const rasm_rhino_drawing* drawing, rasm_rhino_handle* handle);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_drawing_draw(rasm_rhino_session* session, void* pipeline, rasm_rhino_handle handle, rasm_rhino_region destination);

// --- [PIPELINES]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_pipeline_register(rasm_rhino_session* session, const rasm_rhino_pipeline* pipeline, rasm_rhino_pipeline_callbacks callbacks, rasm_rhino_handle* handle);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_realtime_mode_register(
    rasm_rhino_session* session, const rasm_rhino_realtime_mode* mode, rasm_rhino_realtime_callbacks callbacks, rasm_rhino_handle* handle);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_realtime_state_set(rasm_rhino_session* session, rasm_rhino_handle mode, uint32_t instance, const rasm_rhino_realtime_state* state);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_viewport_settings_add(rasm_rhino_session* session, const rasm_rhino_viewport_settings* settings, rasm_rhino_handle* handle);

// --- [LISTS]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_display_list_add(rasm_rhino_session* session, const rasm_rhino_display_list* list, rasm_rhino_display_callbacks callbacks, rasm_rhino_handle* handle);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_display_list_define(rasm_rhino_session* session, rasm_rhino_handle handle, const rasm_rhino_display_list* list);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_display_list_values_set(
    rasm_rhino_session* session, rasm_rhino_handle handle, uint32_t first, const double* _Nullable values, size_t count, rasm_rhino_transition transition);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_display_list_bounds_read(rasm_rhino_session* session, rasm_rhino_handle handle, rasm_rhino_bounding_box* bounds);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_display_list_draw(rasm_rhino_session* session, rasm_rhino_handle handle, void* pipeline);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_display_list_drag(rasm_rhino_session* session, rasm_rhino_handle handle, uint32_t document);

// --- [PICKS]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_pick_filter_register(
    rasm_rhino_session* session, const rasm_rhino_pick_filter* filter, rasm_rhino_pick_filter_callbacks callbacks, rasm_rhino_handle* handle);

// --- [HOSTS]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_host_add(rasm_rhino_session* session, rasm_rhino_handle list, const rasm_rhino_host* host, rasm_rhino_handle* handle);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_host_rebind(rasm_rhino_session* session, rasm_rhino_handle host, rasm_rhino_uuid from, rasm_rhino_uuid to);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_host_focus(rasm_rhino_session* session, uint32_t document);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_host_widgets_read(rasm_rhino_session* session, rasm_rhino_object object, rasm_rhino_rows handles);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
