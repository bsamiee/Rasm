#include "rhino/session/watches.h"

#include "rhino/events/events.h"
#include "rhino/events/watchers.hpp"
#include "rhino/session/session.hpp"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/records.h"

namespace rhino::session {

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_watch_register(rasm_rhino_session* session, const rasm_rhino_watch* watch, rasm_rhino_watch_callbacks callbacks, rasm_rhino_handle* handle) noexcept {
    return entry(
        session_key_of(session),
        values::borrowed(handle),
        [callbacks](rasm_rhino_session& held, const rasm_rhino_watch& described) { return held.events->watch(described, callbacks); },
        values::borrowed(watch));
}

}
