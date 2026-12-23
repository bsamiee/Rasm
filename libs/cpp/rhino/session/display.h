#pragma once

#include <stddef.h>
#include <stdint.h>

#include "rhino/interactive/hosts/attachments.h"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/picks.h"
#include "rhino/values/buffers.h"
#include "rhino/values/errors.h"
#include "rhino/values/geometry.h"
#include "rhino/values/identities.h"
#include "rhino/values/pixels.h"
#include "rhino/viewport/drawings.h"
#include "rhino/viewport/pipelines.h"
#include "rhino/viewport/realtime.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CONTENTS]

[[gnu::nothrow]] rhino_status rhino_content_hold_add(rhino_session* session, int32_t expected_changes, bool wait_cursor, rhino_handle* handle);

// --- [DRAWINGS]

[[gnu::nothrow]] rhino_status rhino_drawing_add(rhino_session* session, const rhino_drawing* drawing, rhino_handle* handle);

[[gnu::nothrow]] rhino_status rhino_drawing_draw(rhino_session* session, void* pipeline, rhino_handle handle, rhino_region destination);

// --- [PIPELINES]

[[gnu::nothrow]] rhino_status rhino_pipeline_register(rhino_session* session, const rhino_pipeline* pipeline, rhino_pipeline_callbacks callbacks, rhino_handle* handle);

[[gnu::nothrow]] rhino_status rhino_frame_start_add(rhino_session* session, rhino_frame_start_callbacks callbacks, rhino_handle* handle);

[[gnu::nothrow]] rhino_status rhino_realtime_mode_register(rhino_session* session, const rhino_realtime_mode* mode, rhino_realtime_callbacks callbacks, rhino_handle* handle);

[[gnu::nothrow]] rhino_status rhino_realtime_state_set(rhino_session* session, rhino_handle mode, uint32_t instance, const rhino_realtime_state* state);

[[gnu::nothrow]] rhino_status rhino_viewport_settings_add(rhino_session* session, const rhino_viewport_settings* settings, rhino_handle* handle);

// --- [LISTS]

[[gnu::nothrow]] rhino_status rhino_display_list_add(
    rhino_session* session, const rhino_display_list* list, rhino_display_callbacks callbacks, rhino_handle* handle, rhino_refused_row* _Nullable refused);

[[gnu::nothrow]] rhino_status rhino_display_list_define(rhino_session* session, rhino_handle handle, const rhino_display_list* list, rhino_refused_row* _Nullable refused);

[[gnu::nothrow]] rhino_status rhino_display_list_values_set(
    rhino_session* session, rhino_handle handle, uint32_t first, const double* _Nullable values, size_t count, rhino_transition transition, const rhino_value_samples* _Nullable sampled);

[[gnu::nothrow]] rhino_status rhino_display_list_bounds_read(rhino_session* session, rhino_handle handle, rhino_bounding_box* bounds);

[[gnu::nothrow]] rhino_status rhino_display_list_view_bounds_read(rhino_session* session, rhino_handle handle, rhino_uuid viewport, rhino_bounding_box* bounds);

[[gnu::nothrow]] rhino_status rhino_display_list_view_presentation_read(rhino_session* session, rhino_handle handle, rhino_uuid viewport, rhino_display_presentation* presentation);

[[gnu::nothrow]] rhino_status rhino_display_list_interrupt(rhino_session* session, rhino_handle handle, uint64_t hold);

[[gnu::nothrow]] rhino_status rhino_display_list_apertures_set(rhino_session* session,
    rhino_handle handle,
    uint64_t definition,
    void* pipeline,
    rhino_pipeline_stage_flags stage,
    const rhino_display_aperture* _Nullable rows,
    size_t row_count,
    const rhino_display_aperture_vertex* _Nullable vertices,
    size_t vertex_count);

[[gnu::nothrow]] rhino_status rhino_display_list_draw(rhino_session* session, rhino_handle handle, void* pipeline);

[[gnu::nothrow]] rhino_status rhino_display_list_drag(rhino_session* session, rhino_handle handle, uint32_t document);

// --- [PICKS]

[[gnu::nothrow]] rhino_status rhino_pick_filter_register(rhino_session* session, const rhino_pick_filter* filter, rhino_pick_filter_callbacks callbacks, rhino_handle* handle);

// --- [HOSTS]

[[gnu::nothrow]] rhino_status rhino_host_add(rhino_session* session, rhino_handle list, const rhino_host* host, rhino_handle* handle);

[[gnu::nothrow]] rhino_status rhino_host_rebind(rhino_session* session, rhino_handle host, rhino_uuid from, rhino_uuid to);

[[gnu::nothrow]] rhino_status rhino_host_focus(rhino_session* session, uint32_t document);

[[gnu::nothrow]] rhino_status rhino_host_widgets_read(rhino_session* session, rhino_object object, rhino_rows handles);

[[gnu::nothrow]] rhino_status rhino_panel_visible(uint32_t document, rhino_uuid panel, bool selected, bool* visible);

[[gnu::nothrow]] rhino_status rhino_panel_open(uint32_t document, rhino_uuid panel, bool selected);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
