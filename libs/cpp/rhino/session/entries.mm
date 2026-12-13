#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <bit>
#include <chrono>
#include <cstdint>
#include <ctime>
#include <memory>
#include <span>

#include "rhino/core/callbacks.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/document/document.h"
#include "rhino/document/state.hpp"
#include "rhino/events/events.h"
#include "rhino/events/state.hpp"
#include "rhino/interactive/gestures/drags.hpp"
#include "rhino/interactive/hosts.h"
#include "rhino/interactive/hosts/state.hpp"
#include "rhino/interactive/input.h"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/render/render.h"
#include "rhino/render/state.hpp"
#include "rhino/session/session.hpp"
#include "rhino/viewport/display.h"
#include "rhino/viewport/state.hpp"

namespace rasm::rhino {

// --- [COMPOSITION] ---------------------------------------------------------------------

// --- [DOCUMENTS]

extern "C" rasm_rhino_status rasm_rhino_input_pick_filter_register(
    rasm_rhino_session* session, const rasm_rhino_pick_filter* description, rasm_rhino_pick_filter_callbacks callbacks, rasm_rhino_handle* filter) noexcept {
    return entry(
        session_key_of(session),
        borrowed(filter),
        [callbacks](rasm_rhino_session& held, const rasm_rhino_pick_filter& spec) { return held.document->register_pick_filter(spec, callbacks); },
        borrowed(description));
}

extern "C" rasm_rhino_status rasm_rhino_document_snapshot_hold(rasm_rhino_session* session, uint32_t document, rasm_rhino_handle* handle) noexcept {
    return entry(session_key_of(session), borrowed(handle), [document](rasm_rhino_session& held) { return held.document->hold_snapshot(document); });
}

extern "C" rasm_rhino_status rasm_rhino_document_snapshot_hold_restore(rasm_rhino_session* session, rasm_rhino_handle handle) noexcept {
    return entry(session_key_of(session), [handle](rasm_rhino_session& held) { return held.document->restore_snapshot_hold(handle); });
}

extern "C" rasm_rhino_status rasm_rhino_document_history_pause_add(rasm_rhino_session* session, uint32_t document, rasm_rhino_handle* handle) noexcept {
    return entry(session_key_of(session), borrowed(handle), [document](rasm_rhino_session& held) { return held.document->pause_history(document); });
}

// --- [EVENTS]

extern "C" rasm_rhino_status rasm_rhino_events_watcher_register(
    rasm_rhino_session* session, uint64_t kinds, rasm_rhino_headless_flags headless, rasm_rhino_uuid subject, rasm_rhino_event_watcher_callbacks callbacks, rasm_rhino_handle* handle) noexcept {
    return entry(session_key_of(session), borrowed(handle), [kinds, headless, subject, callbacks](rasm_rhino_session& held) {
        return held.events->watch(kinds, headless, std::bit_cast<ON_UUID>(subject), callbacks);
    });
}

// --- [RENDERING]

extern "C" rasm_rhino_status rasm_rhino_content_pause_add(rasm_rhino_session* session, int32_t expected_changes, bool wait_cursor, rasm_rhino_handle* pause) noexcept {
    return entry(session_key_of(session), borrowed(pause), [expected_changes, wait_cursor](rasm_rhino_session& held) { return held.render->pause(expected_changes, wait_cursor); });
}

// --- [IMAGES]

extern "C" rasm_rhino_status rasm_rhino_display_image_define(rasm_rhino_session* session, const rasm_rhino_image_definition* definition, rasm_rhino_handle* image) noexcept {
    return entry(
        session_key_of(session),
        borrowed(image),
        [](rasm_rhino_session& held, const rasm_rhino_image_definition& spec) static { return viewport::define_image(*held.viewport, spec); },
        borrowed(definition));
}

extern "C" rasm_rhino_status rasm_rhino_display_image_draw(rasm_rhino_session* session, void* pipeline, rasm_rhino_handle image, rasm_rhino_viewport_rectangle destination) noexcept {
    return entry(
        session_key_of(session),
        [image, destination](rasm_rhino_session& held, CRhinoDisplayPipeline& target) { return viewport::draw(*held.viewport, target, image, destination); },
        borrowed(static_cast<CRhinoDisplayPipeline*>(pipeline)));
}

// --- [LISTS]

extern "C" rasm_rhino_status rasm_rhino_display_list_add(rasm_rhino_session* session, const rasm_rhino_display_list* list, rasm_rhino_display_callbacks callbacks, rasm_rhino_handle* handle) noexcept {
    return entry(
        session_key_of(session),
        borrowed(handle),
        [callbacks](rasm_rhino_session& held, const rasm_rhino_display_list& spec) {
            return require_callbacks(callbacks).and_then([&held, &spec, callbacks] { return scene::add_list(*held.scene, spec, callbacks); });
        },
        borrowed(list));
}

extern "C" rasm_rhino_status rasm_rhino_display_list_define(rasm_rhino_session* session, rasm_rhino_handle handle, const rasm_rhino_display_list* list) noexcept {
    return entry(session_key_of(session), [handle](rasm_rhino_session& held, const rasm_rhino_display_list& spec) { return scene::define_list(*held.scene, handle, spec); }, borrowed(list));
}

extern "C" rasm_rhino_status rasm_rhino_display_list_values_set(
    rasm_rhino_session* session, rasm_rhino_handle handle, uint32_t first, const double* _Nullable values, size_t count, rasm_rhino_transition transition) noexcept {
    const auto now = scene::Clock::now();
    return entry(session_key_of(session), [handle, first, values, count, transition, now](rasm_rhino_session& held) {
        return elements_of(values, count).and_then([&](std::span<const double> taken) { return scene::set_list_values(*held.scene, handle, first, taken, transition, now); });
    });
}

extern "C" rasm_rhino_status rasm_rhino_display_list_bounds_read(rasm_rhino_session* session, rasm_rhino_handle handle, rasm_rhino_bounding_box* bounds) noexcept {
    const auto now = scene::Clock::now();
    return entry(session_key_of(session), borrowed(bounds), [handle, now](rasm_rhino_session& held) { return scene::read_list_bounds(*held.scene, handle, now); });
}

extern "C" rasm_rhino_status rasm_rhino_display_list_draw(rasm_rhino_session* session, rasm_rhino_handle handle, void* pipeline) noexcept {
    const auto now = scene::Clock::now();
    return entry(
        session_key_of(session),
        [handle, now](rasm_rhino_session& held, CRhinoDisplayPipeline& target) { return scene::draw_list(*held.scene, handle, target, now); },
        borrowed(static_cast<CRhinoDisplayPipeline*>(pipeline)));
}

extern "C" rasm_rhino_status rasm_rhino_input_list_drag(rasm_rhino_session* session, rasm_rhino_handle handle, uint32_t document) noexcept {
    const auto now = scene::Clock::now();
    return entry(session_key_of(session), [handle, document, now](rasm_rhino_session& held) {
        return build_from([&held, now](const std::shared_ptr<scene::List>& list, const CRhinoDoc& target) { return input::gizmo(*held.scene, list, target, now); },
            held.scene->lists.find(handle),
            document_of(document));
    });
}

// --- [HOSTS]

extern "C" rasm_rhino_status rasm_rhino_host_add(rasm_rhino_session* session, rasm_rhino_handle list, const rasm_rhino_host* spec, rasm_rhino_handle* host) noexcept {
    return entry(
        session_key_of(session),
        borrowed(host),
        [list](rasm_rhino_session& held, const rasm_rhino_host& description) {
            const auto now = scene::Clock::now();
            const auto uptime = std::chrono::nanoseconds{static_cast<std::chrono::nanoseconds::rep>(clock_gettime_nsec_np(CLOCK_UPTIME_RAW))};
            const auto boot = now - std::chrono::duration_cast<scene::Clock::duration>(uptime);
            return hosts::add(*held.scene, *held.ui, *held.widgets, *held.grips, list, description, now, boot);
        },
        borrowed(spec));
}

extern "C" rasm_rhino_status rasm_rhino_host_focus(rasm_rhino_session* session, uint32_t document) noexcept {
    const auto now = scene::Clock::now();
    return entry(session_key_of(session), [document, now](rasm_rhino_session& held) { return ui::focus_ui_object(*held.scene, *held.ui, document, now); });
}

}
