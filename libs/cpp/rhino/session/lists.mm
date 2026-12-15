#include "rhino/session/lists.h"

#include <memory>
#include <span>

#include "rhino/interactive/gestures/transforms.hpp"
#include "rhino/interactive/lists/pools.h"
#include "rhino/interactive/lists/styles.h"
#include "rhino/interactive/scene/cache.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/session/session.hpp"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/interop.hpp"
#include "rhino/values/records.h"
#include "rhino/values/registrations.hpp"

namespace rhino::session {

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_display_list_add(rasm_rhino_session* session, const rasm_rhino_display_list* list, rasm_rhino_display_callbacks callbacks, rasm_rhino_handle* handle) noexcept {
    return entry(
        session_key_of(session),
        values::borrowed(handle),
        [callbacks](rasm_rhino_session& held, const rasm_rhino_display_list& spec) {
            return values::require_callbacks(callbacks).and_then([&held, &spec, callbacks] { return interactive::scene::add_list(*held.interactive->scene, spec, callbacks); });
        },
        values::borrowed(list));
}

extern "C" rasm_rhino_status rasm_rhino_display_list_define(rasm_rhino_session* session, rasm_rhino_handle handle, const rasm_rhino_display_list* list) noexcept {
    return entry(
        session_key_of(session),
        [handle](rasm_rhino_session& held, const rasm_rhino_display_list& spec) { return interactive::scene::define_list(*held.interactive->scene, handle, spec); },
        values::borrowed(list));
}

extern "C" rasm_rhino_status rasm_rhino_display_list_values_set(
    rasm_rhino_session* session, rasm_rhino_handle handle, uint32_t first, const double* _Nullable values, size_t count, rasm_rhino_transition transition) noexcept {
    const auto now = interactive::scene::Clock::now();
    return entry(session_key_of(session), [handle, first, values, count, transition, now](rasm_rhino_session& held) {
        return values::elements_of(values, count).and_then([&](std::span<const double> taken) {
            return interactive::scene::set_list_values(*held.interactive->scene, handle, first, taken, transition, now);
        });
    });
}

extern "C" rasm_rhino_status rasm_rhino_display_list_bounds_read(rasm_rhino_session* session, rasm_rhino_handle handle, rasm_rhino_bounding_box* bounds) noexcept {
    const auto now = interactive::scene::Clock::now();
    return entry(session_key_of(session), values::borrowed(bounds), [handle, now](rasm_rhino_session& held) { return interactive::scene::read_list_bounds(*held.interactive->scene, handle, now); });
}

extern "C" rasm_rhino_status rasm_rhino_display_list_draw(rasm_rhino_session* session, rasm_rhino_handle handle, void* pipeline) noexcept {
    const auto now = interactive::scene::Clock::now();
    return entry(
        session_key_of(session),
        [handle, now](rasm_rhino_session& held, CRhinoDisplayPipeline& target) { return interactive::scene::draw_list(*held.interactive->scene, handle, target, now); },
        values::borrowed(static_cast<CRhinoDisplayPipeline*>(pipeline)));
}

extern "C" rasm_rhino_status rasm_rhino_display_list_drag(rasm_rhino_session* session, rasm_rhino_handle handle, uint32_t document) noexcept {
    const auto now = interactive::scene::Clock::now();
    return entry(session_key_of(session), [handle, document, now](rasm_rhino_session& held) {
        return values::build_from(
            [&held, now](const std::shared_ptr<interactive::scene::List>& list, const CRhinoDoc& target) { return interactive::gestures::gizmo(*held.interactive->scene, list, target, now); },
            held.interactive->scene->lists.find(handle),
            values::document_of(document));
    });
}

}
