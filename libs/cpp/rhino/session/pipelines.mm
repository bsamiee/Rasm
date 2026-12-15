#include "rhino/session/pipelines.h"

#include <cstdint>

#include "rhino/session/session.hpp"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/records.h"
#include "rhino/viewport/pipelines/realtime.h"
#include "rhino/viewport/pipelines/registrations.h"
#include "rhino/viewport/pipelines/settings.h"
#include "rhino/viewport/state.hpp"

namespace rhino::session {

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_pipeline_register(
    rasm_rhino_session* session, const rasm_rhino_pipeline* pipeline, rasm_rhino_pipeline_callbacks callbacks, rasm_rhino_handle* handle) noexcept {
    return entry(
        session_key_of(session),
        values::borrowed(handle),
        [callbacks](rasm_rhino_session& held, const rasm_rhino_pipeline& described) { return viewport::register_pipeline(*held.viewport, described, callbacks); },
        values::borrowed(pipeline));
}

extern "C" rasm_rhino_status rasm_rhino_realtime_mode_register(
    rasm_rhino_session* session, const rasm_rhino_realtime_mode* mode, rasm_rhino_realtime_callbacks callbacks, rasm_rhino_handle* handle) noexcept {
    return entry(
        session_key_of(session),
        values::borrowed(handle),
        [callbacks](rasm_rhino_session& held, const rasm_rhino_realtime_mode& described) { return viewport::register_mode(*held.viewport, described, callbacks); },
        values::borrowed(mode));
}

extern "C" rasm_rhino_status rasm_rhino_realtime_state_set(rasm_rhino_session* session, rasm_rhino_handle mode, uint32_t instance, const rasm_rhino_realtime_state* state) noexcept {
    return entry(
        session_key_of(session),
        [mode, instance](rasm_rhino_session& held, const rasm_rhino_realtime_state& stated) { return viewport::set_mode_state(*held.viewport, mode, instance, stated); },
        values::borrowed(state));
}

extern "C" rasm_rhino_status rasm_rhino_viewport_settings_add(rasm_rhino_session* session, const rasm_rhino_viewport_settings* settings, rasm_rhino_handle* handle) noexcept {
    return entry(
        session_key_of(session),
        values::borrowed(handle),
        [](rasm_rhino_session& held, const rasm_rhino_viewport_settings& stated) static { return viewport::apply_settings(*held.viewport, stated); },
        values::borrowed(settings));
}

}
