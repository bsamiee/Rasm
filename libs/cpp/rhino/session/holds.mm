#include "rhino/session/holds.h"

#include <magic_enum/magic_enum.hpp>

#include "rhino/document/state.hpp"
#include "rhino/events/watchers.hpp"
#include "rhino/render/state.hpp"
#include "rhino/session/session.hpp"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/handles.h"

namespace rhino::session {

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_hold_add(rasm_rhino_session* session, const rasm_rhino_hold* hold, rasm_rhino_handle* handle) noexcept {
    return entry(
        session_key_of(session),
        values::borrowed(handle),
        [](rasm_rhino_session& held, const rasm_rhino_hold& asked) static {
            return values::visit_enumerator(asked.kind,
                values::Overloaded{
                    [&](magic_enum::enum_constant<rasm_rhino_hold_kind_snapshot>) { return held.document->hold_snapshot(asked.data.document); },
                    [&](magic_enum::enum_constant<rasm_rhino_hold_kind_history_recording>) { return held.document->pause_history(asked.data.document); },
                    [&](magic_enum::enum_constant<rasm_rhino_hold_kind_content_changes>) { return held.render->pause(asked.data.contents.expected_changes, asked.data.contents.wait_cursor); },
                    [&](magic_enum::enum_constant<rasm_rhino_hold_kind_main_loop>) { return held.events->continue_main_loop(); }
                });
        },
        values::borrowed(hold));
}

extern "C" rasm_rhino_status rasm_rhino_hold_restore(rasm_rhino_session* session, rasm_rhino_handle handle) noexcept {
    return entry(session_key_of(session), [handle](rasm_rhino_session& held) { return held.document->restore_snapshot_hold(handle); });
}

}
