#pragma once

#include <stdint.h>

#include "rhino/values/buffers.h"
#include "rhino/values/errors.h"
#include "rhino/values/identities.h"
#include "rhino/values/pixels.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rhino_render_region_output : uint32_t { rhino_render_region_output_window, rhino_render_region_output_viewport, rhino_render_region_output_enlarged } rhino_render_region_output;

typedef struct rhino_render_request {
    rhino_uuid renderer;
    rhino_region area;
    uint32_t view;
    rhino_render_region_output output;
    bool preview;
    bool scripted;
    uint8_t reserved[2];
} rhino_render_request;

typedef struct rhino_render_launch {
    rhino_uuid session;
    uint32_t command_result;
} rhino_render_launch;

typedef enum rhino_render_session_status : uint32_t {
    rhino_render_session_status_quiescent,
    rhino_render_session_status_initializing,
    rhino_render_session_status_rendering,
    rhino_render_session_status_paused,
    rhino_render_session_status_completed,
    rhino_render_session_status_canceled,
    rhino_render_session_status_aborted,
    rhino_render_session_status_failed,
    rhino_render_session_status_reusing,
    rhino_render_session_status_disposed,
    rhino_render_session_status_deleted,
    rhino_render_session_status_waiting
} rhino_render_session_status;

typedef struct rhino_render_session {
    rhino_uuid id;
    rhino_uuid renderer;
    uint32_t document;
    rhino_render_session_status status;
    int32_t elapsed_seconds;
    bool valuable;
    bool canceled;
    bool can_pause;
    bool newest;
    bool oldest;
    uint8_t reserved[3];
} rhino_render_session;

typedef struct rhino_render_session_request {
    rhino_uuid id;
    rhino_uuid renderer;
    uint32_t document;
    bool quiescent;
    bool initializing;
    uint8_t reserved[2];
} rhino_render_session_request;

typedef enum rhino_render_session_command : uint32_t {
    rhino_render_session_command_pause,
    rhino_render_session_command_resume,
    rhino_render_session_command_stop,
    rhino_render_session_command_close
} rhino_render_session_command;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rhino_status rhino_render_start(uint32_t document, const rhino_render_request* request, rhino_render_launch* result);

[[gnu::nothrow]] rhino_status rhino_render_sessions_read(const rhino_render_session_request* request, rhino_rows sessions);

[[gnu::nothrow]] rhino_status rhino_render_session_control(rhino_uuid id, rhino_render_session_command command);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
