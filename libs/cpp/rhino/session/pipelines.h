#pragma once

#include <stdint.h>

#include "rhino/values/errors.h"
#include "rhino/values/records.h"
#include "rhino/viewport/pipelines/realtime.h"
#include "rhino/viewport/pipelines/registrations.h"
#include "rhino/viewport/pipelines/settings.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_pipeline_register(rasm_rhino_session* session, const rasm_rhino_pipeline* pipeline, rasm_rhino_pipeline_callbacks callbacks, rasm_rhino_handle* handle);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_realtime_mode_register(
    rasm_rhino_session* session, const rasm_rhino_realtime_mode* mode, rasm_rhino_realtime_callbacks callbacks, rasm_rhino_handle* handle);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_realtime_state_set(rasm_rhino_session* session, rasm_rhino_handle mode, uint32_t instance, const rasm_rhino_realtime_state* state);

[[gnu::nothrow]] rasm_rhino_status rasm_rhino_viewport_settings_add(rasm_rhino_session* session, const rasm_rhino_viewport_settings* settings, rasm_rhino_handle* handle);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
