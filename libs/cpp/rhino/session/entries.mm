#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <Foundation/NSProcessInfo.h>

#include <bit>
#include <expected>
#include <memory>
#include <span>

#include "rhino/core/boundary.hpp"
#include "rhino/core/callbacks.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/core/runtime.h"
#include "rhino/core/status.hpp"
#include "rhino/document/document.h"
#include "rhino/document/state.hpp"
#include "rhino/events/events.h"
#include "rhino/events/state.hpp"
#include "rhino/interactive/gestures/drags.hpp"
#include "rhino/interactive/grips.h"
#include "rhino/interactive/hosts/grips/state.hpp"
#include "rhino/interactive/hosts/overlay/overlay.hpp"
#include "rhino/interactive/hosts/widget/state.hpp"
#include "rhino/interactive/input.h"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/ui.h"
#include "rhino/interactive/widgets.h"
#include "rhino/session/session.hpp"
#include "rhino/viewport/display.h"
#include "rhino/viewport/state.hpp"

namespace rasm::rhino {

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_input_pick_filter_register(rasm_rhino_session* session, rasm_rhino_pick_filter_callbacks callbacks, rasm_rhino_handle* filter) noexcept {
    return boundary(borrowed(filter), [callbacks](rasm_rhino_session& held) { return held.document->register_pick_filter(callbacks); }, borrowed(session));
}

extern "C" rasm_rhino_status rasm_rhino_events_watcher_register(rasm_rhino_session* session,
                                                                rasm_rhino_event_kind kind,
                                                                rasm_rhino_headless_flags headless,
                                                                rasm_rhino_uuid subject,
                                                                rasm_rhino_event_watcher_callbacks callbacks,
                                                                rasm_rhino_handle* handle) noexcept {
    return boundary(
        borrowed(handle),
        [kind, headless, subject, callbacks](rasm_rhino_session& held) { return held.events->watch(kind, headless, std::bit_cast<ON_UUID>(subject), callbacks); },
        borrowed(session));
}

extern "C" rasm_rhino_status rasm_rhino_display_bitmap_image_define(rasm_rhino_session* session, rasm_rhino_bitmap bitmap, rasm_rhino_handle* image) noexcept {
    return boundary(borrowed(image), [bitmap](rasm_rhino_session& held) { return viewport::define_bitmap(*held.viewport, bitmap); }, borrowed(session));
}

extern "C" rasm_rhino_status rasm_rhino_display_svg_image_define(rasm_rhino_session* session, const void* svg, rasm_rhino_handle* image) noexcept {
    return boundary(
        borrowed(image),
        [](rasm_rhino_session& held, const ON_wString& text) static { return viewport::define_svg(*held.viewport, text); },
        borrowed(session),
        borrowed(static_cast<const ON_wString*>(svg)));
}

extern "C" rasm_rhino_status rasm_rhino_display_image_draw(rasm_rhino_session* session, void* pipeline, rasm_rhino_handle image, rasm_rhino_viewport_rectangle destination) noexcept {
    return boundary([image, destination](rasm_rhino_session& held, CRhinoDisplayPipeline& target) { return viewport::draw(*held.viewport, target, image, destination); },
                    borrowed(session),
                    borrowed(static_cast<CRhinoDisplayPipeline*>(pipeline)));
}

extern "C" rasm_rhino_status rasm_rhino_display_list_add(rasm_rhino_session* session, const rasm_rhino_display_list* list, rasm_rhino_display_callbacks callbacks, rasm_rhino_handle* handle) noexcept {
    return boundary(
        borrowed(handle),
        [callbacks](rasm_rhino_session& held, const rasm_rhino_display_list& spec) {
            return require_callbacks(callbacks).and_then([&held, &spec, callbacks] { return scene::add_list(*held.scene, spec, callbacks); });
        },
        borrowed(session),
        borrowed(list));
}

extern "C" rasm_rhino_status rasm_rhino_display_list_define(rasm_rhino_session* session, rasm_rhino_handle handle, const rasm_rhino_display_list* list) noexcept {
    return boundary([handle](rasm_rhino_session& held, const rasm_rhino_display_list& spec) { return scene::define_list(*held.scene, handle, spec); }, borrowed(session), borrowed(list));
}

extern "C" rasm_rhino_status rasm_rhino_display_conduit_add(rasm_rhino_session* session, rasm_rhino_handle list, const rasm_rhino_conduit* conduit, rasm_rhino_handle* host) noexcept {
    return boundary(
        borrowed(host), [list](rasm_rhino_session& held, const rasm_rhino_conduit& spec) { return scene::add_conduit(*held.scene, list, spec); }, borrowed(session), borrowed(conduit));
}

extern "C" rasm_rhino_status
rasm_rhino_display_list_values_set(rasm_rhino_session* session, rasm_rhino_handle handle, uint32_t first, const double* _Nullable values, size_t count, rasm_rhino_transition transition) noexcept {
    return boundary(
        [handle, first, given = elements_of(values, count), transition, now = scene::Clock::now()](rasm_rhino_session& held) {
            return given.and_then([&](std::span<const double> taken) { return scene::set_list_values(*held.scene, handle, first, taken, transition, now); });
        },
        borrowed(session));
}

extern "C" rasm_rhino_status rasm_rhino_display_list_bounds_read(rasm_rhino_session* session, rasm_rhino_handle handle, rasm_rhino_bounding_box* bounds) noexcept {
    return boundary(borrowed(bounds), [handle, now = scene::Clock::now()](rasm_rhino_session& held) { return scene::read_list_bounds(*held.scene, handle, now); }, borrowed(session));
}

extern "C" rasm_rhino_status rasm_rhino_display_list_draw(rasm_rhino_session* session, rasm_rhino_handle handle, void* pipeline) noexcept {
    return boundary([handle, now = scene::Clock::now()](rasm_rhino_session& held, CRhinoDisplayPipeline& target) { return scene::draw_list(*held.scene, handle, target, now); },
                    borrowed(session),
                    borrowed(static_cast<CRhinoDisplayPipeline*>(pipeline)));
}

extern "C" rasm_rhino_status rasm_rhino_input_list_drag(rasm_rhino_session* session, rasm_rhino_handle handle, uint32_t document) noexcept {
    return boundary(
        [handle, document, now = scene::Clock::now()](rasm_rhino_session& held) {
            return build_from([&held, now](const std::shared_ptr<scene::List>& list, const CRhinoDoc& target) { return input::gizmo(*held.scene, list, target, now); },
                              held.scene->lists.find(handle),
                              document_of(document));
        },
        borrowed(session));
}

extern "C" rasm_rhino_status rasm_rhino_ui_object_add(rasm_rhino_session* session, rasm_rhino_handle list, const rasm_rhino_overlay* overlay, rasm_rhino_handle* host) noexcept {
    return boundary(
        borrowed(host),
        [list, now = scene::Clock::now(), uptime_seconds = NSProcessInfo.processInfo.systemUptime](rasm_rhino_session& held, const rasm_rhino_overlay& spec) {
            return ui::add_ui_object(*held.scene, *held.ui, list, spec, now, uptime_seconds);
        },
        borrowed(session),
        borrowed(overlay));
}

extern "C" rasm_rhino_status rasm_rhino_ui_object_focus(rasm_rhino_session* session, uint32_t document) noexcept {
    return boundary([document, now = scene::Clock::now()](rasm_rhino_session& held) { return ui::focus_ui_object(*held.scene, *held.ui, document, now); }, borrowed(session));
}

extern "C" rasm_rhino_status rasm_rhino_widgets_object_add(rasm_rhino_session* session, rasm_rhino_handle list, const rasm_rhino_object_host* object_host, rasm_rhino_handle* host) noexcept {
    return boundary(
        borrowed(host),
        [list](rasm_rhino_session& held, const rasm_rhino_object_host& spec) { return widgets::add_object(*held.scene, *held.widgets, *held.grips, list, spec); },
        borrowed(session),
        borrowed(object_host));
}

extern "C" rasm_rhino_status rasm_rhino_widgets_phantom_object_add(rasm_rhino_session* session, rasm_rhino_handle list, uint32_t document, rasm_rhino_handle* host) noexcept {
    return boundary(
        borrowed(host), [list, document](rasm_rhino_session& held) { return widgets::add_phantom(*held.scene, *held.widgets, *held.grips, list, document); }, borrowed(session));
}

extern "C" rasm_rhino_status rasm_rhino_grips_enable(rasm_rhino_session* session, rasm_rhino_handle list, rasm_rhino_object object, rasm_rhino_handle* host) noexcept {
    return boundary(
        borrowed(host),
        [list, object, now = scene::Clock::now()](rasm_rhino_session& held) { return grips::attach_grips(*held.scene, *held.grips, list, object, now); },
        borrowed(session));
}

}
