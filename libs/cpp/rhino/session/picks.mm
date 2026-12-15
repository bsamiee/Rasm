#include "rhino/session/picks.h"

#include "rhino/interactive/picks/filters.h"
#include "rhino/interactive/picks/filters.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/session/session.hpp"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/records.h"

namespace rhino::session {

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_pick_filter_register(
    rasm_rhino_session* session, const rasm_rhino_pick_filter* filter, rasm_rhino_pick_filter_callbacks callbacks, rasm_rhino_handle* handle) noexcept {
    return entry(
        session_key_of(session),
        values::borrowed(handle),
        [callbacks](rasm_rhino_session& held, const rasm_rhino_pick_filter& described) { return held.interactive->filters->add(described, callbacks); },
        values::borrowed(filter));
}

}
