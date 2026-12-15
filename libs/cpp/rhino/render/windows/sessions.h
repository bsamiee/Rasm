#pragma once

#include <stdint.h>

#include "rhino/values/errors.h"
#include "rhino/values/records.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum rasm_rhino_render_region_output : uint32_t {
    rasm_rhino_render_region_output_window,
    rasm_rhino_render_region_output_viewport,
    rasm_rhino_render_region_output_enlarged
} rasm_rhino_render_region_output;

typedef enum rasm_rhino_render_session_status : uint32_t {
    rasm_rhino_render_session_status_quiescent,
    rasm_rhino_render_session_status_initializing,
    rasm_rhino_render_session_status_rendering,
    rasm_rhino_render_session_status_paused,
    rasm_rhino_render_session_status_completed,
    rasm_rhino_render_session_status_canceled,
    rasm_rhino_render_session_status_aborted,
    rasm_rhino_render_session_status_failed,
    rasm_rhino_render_session_status_reusing,
    rasm_rhino_render_session_status_disposed,
    rasm_rhino_render_session_status_deleted,
    rasm_rhino_render_session_status_waiting
} rasm_rhino_render_session_status;

typedef enum rasm_rhino_render_session_order : uint32_t { rasm_rhino_render_session_order_most_recent, rasm_rhino_render_session_order_oldest } rasm_rhino_render_session_order;

// --- [MODELS] --------------------------------------------------------------------------

typedef struct rasm_rhino_render_request {
    rasm_rhino_uuid renderer;
    rasm_rhino_region area;
    uint32_t view;
    rasm_rhino_render_region_output output;
    bool preview;
    bool scripted;
    uint8_t reserved[2];
} rasm_rhino_render_request;

typedef struct rasm_rhino_render_session_request {
    rasm_rhino_uuid id;
    rasm_rhino_render_session_order order;
    bool by_renderer;
    bool quiescent;
    bool initializing;
    uint8_t reserved;
} rasm_rhino_render_session_request;

typedef struct rasm_rhino_render_session {
    rasm_rhino_uuid id;
    rasm_rhino_uuid renderer;
    uint32_t document;
    rasm_rhino_render_session_status status;
    int32_t elapsed_seconds;
    bool valuable;
    bool canceled;
    uint8_t reserved[2];
} rasm_rhino_render_session;

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [STARTS]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_render_start(uint32_t document, const rasm_rhino_render_request* request, uint32_t* command_result);

// --- [SESSIONS]

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_render_session_read(const rasm_rhino_render_session_request* request, rasm_rhino_render_session* session);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_render_session_stop(rasm_rhino_uuid id);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_render_session_close(rasm_rhino_uuid id);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
