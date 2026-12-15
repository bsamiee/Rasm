#include "rhino/session/drawings.h"

#include "rhino/session/session.hpp"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/records.h"
#include "rhino/viewport/drawings/bitmaps.h"
#include "rhino/viewport/state.hpp"

namespace rhino::session {

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_drawing_add(rasm_rhino_session* session, const rasm_rhino_drawing* drawing, rasm_rhino_handle* handle) noexcept {
    return entry(
        session_key_of(session),
        values::borrowed(handle),
        [](rasm_rhino_session& held, const rasm_rhino_drawing& described) static { return viewport::add_drawing(*held.viewport, described); },
        values::borrowed(drawing));
}

extern "C" rasm_rhino_status rasm_rhino_drawing_draw(rasm_rhino_session* session, void* pipeline, rasm_rhino_handle handle, rasm_rhino_region destination) noexcept {
    return entry(
        session_key_of(session),
        [handle, destination](rasm_rhino_session& held, CRhinoDisplayPipeline& target) { return viewport::draw(*held.viewport, target, handle, destination); },
        values::borrowed(static_cast<CRhinoDisplayPipeline*>(pipeline)));
}

}
