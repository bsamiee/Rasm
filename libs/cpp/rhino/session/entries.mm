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
    return boundary(borrowed(filter),
                    [session, callbacks] { return present(session, Refusal::invalid).and_then([callbacks](rasm_rhino_session& held) { return held.document->register_pick_filter(callbacks); }); });
}

extern "C" rasm_rhino_status rasm_rhino_events_watcher_register(rasm_rhino_session* session,
                                                                rasm_rhino_event_kind kind,
                                                                rasm_rhino_headless_flags headless,
                                                                rasm_rhino_uuid subject,
                                                                rasm_rhino_event_watcher_callbacks callbacks,
                                                                rasm_rhino_handle* handle) noexcept {
    return boundary(borrowed(handle), [session, kind, headless, subject, callbacks] {
        return present(session, Refusal::invalid).and_then([kind, headless, subject, callbacks](rasm_rhino_session& held) {
            return held.events->watch(kind, headless, std::bit_cast<ON_UUID>(subject), callbacks);
        });
    });
}

extern "C" rasm_rhino_status rasm_rhino_display_bitmap_image_define(rasm_rhino_session* session, rasm_rhino_bitmap bitmap, rasm_rhino_handle* image) noexcept {
    return boundary(borrowed(image),
                    [session, bitmap] { return present(session, Refusal::invalid).and_then([&bitmap](rasm_rhino_session& held) { return viewport::define_bitmap(*held.viewport, bitmap); }); });
}

extern "C" rasm_rhino_status rasm_rhino_display_svg_image_define(rasm_rhino_session* session, const void* svg, rasm_rhino_handle* image) noexcept {
    return boundary(borrowed(image), [session, svg] {
        return build_from([](rasm_rhino_session& held, const ON_wString& text) { return viewport::define_svg(*held.viewport, text); },
                          present(session, Refusal::invalid),
                          present(static_cast<const ON_wString*>(svg), Refusal::invalid));
    });
}

extern "C" rasm_rhino_status rasm_rhino_display_image_draw(rasm_rhino_session* session, void* pipeline, rasm_rhino_handle image, rasm_rhino_viewport_rectangle destination) noexcept {
    return boundary([session, pipeline, image, destination] {
        return build_from([image, destination](rasm_rhino_session& held, CRhinoDisplayPipeline& target) { return viewport::draw(*held.viewport, target, image, destination); },
                          present(session, Refusal::invalid),
                          present(static_cast<CRhinoDisplayPipeline*>(pipeline), Refusal::invalid));
    });
}

extern "C" rasm_rhino_status rasm_rhino_display_list_add(rasm_rhino_session* session, const rasm_rhino_display_list* list, rasm_rhino_display_callbacks callbacks, rasm_rhino_handle* handle) noexcept {
    return boundary(borrowed(handle), [session, list, callbacks] {
        return require_callbacks(callbacks).and_then([session, list, callbacks] {
            return build_from([callbacks](rasm_rhino_session& held, const rasm_rhino_display_list& spec) { return scene::add_list(*held.scene, spec, callbacks); },
                              present(session, Refusal::invalid),
                              present(list, Refusal::invalid));
        });
    });
}

extern "C" rasm_rhino_status rasm_rhino_display_list_define(rasm_rhino_session* session, rasm_rhino_handle handle, const rasm_rhino_display_list* list) noexcept {
    return boundary([session, handle, list] {
        return build_from([handle](rasm_rhino_session& held, const rasm_rhino_display_list& spec) { return scene::define_list(*held.scene, handle, spec); },
                          present(session, Refusal::invalid),
                          present(list, Refusal::invalid));
    });
}

extern "C" rasm_rhino_status rasm_rhino_display_conduit_add(rasm_rhino_session* session, rasm_rhino_handle list, const rasm_rhino_conduit* conduit, rasm_rhino_handle* host) noexcept {
    return boundary(borrowed(host), [session, list, conduit] {
        return build_from([list](rasm_rhino_session& held, const rasm_rhino_conduit& spec) { return scene::add_conduit(*held.scene, list, spec); },
                          present(session, Refusal::invalid),
                          present(conduit, Refusal::invalid));
    });
}

extern "C" rasm_rhino_status
rasm_rhino_display_list_values_set(rasm_rhino_session* session, rasm_rhino_handle handle, uint32_t first, const double* _Nullable values, size_t count, rasm_rhino_transition transition) noexcept {
    const scene::Clock::time_point now = scene::Clock::now();
    return boundary([session, handle, first, values, count, transition, now] {
        return build_from(
            [handle, first, transition, now](rasm_rhino_session& held, std::span<const double> given) { return scene::set_list_values(*held.scene, handle, first, given, transition, now); },
            present(session, Refusal::invalid),
            elements_of(values, count));
    });
}

extern "C" rasm_rhino_status rasm_rhino_display_list_bounds_read(rasm_rhino_session* session, rasm_rhino_handle handle, rasm_rhino_bounding_box* bounds) noexcept {
    const scene::Clock::time_point now = scene::Clock::now();
    return boundary(borrowed(bounds), [session, handle, now] {
        return present(session, Refusal::invalid).and_then([handle, now](rasm_rhino_session& held) { return scene::read_list_bounds(*held.scene, handle, now); });
    });
}

extern "C" rasm_rhino_status rasm_rhino_display_list_draw(rasm_rhino_session* session, rasm_rhino_handle handle, void* pipeline) noexcept {
    const scene::Clock::time_point now = scene::Clock::now();
    return boundary([session, handle, pipeline, now] {
        return build_from([handle, now](rasm_rhino_session& held, CRhinoDisplayPipeline& target) { return scene::draw_list(*held.scene, handle, target, now); },
                          present(session, Refusal::invalid),
                          present(static_cast<CRhinoDisplayPipeline*>(pipeline), Refusal::invalid));
    });
}

extern "C" rasm_rhino_status rasm_rhino_input_list_drag(rasm_rhino_session* session, rasm_rhino_handle handle, uint32_t document) noexcept {
    const scene::Clock::time_point now = scene::Clock::now();
    return boundary([session, handle, document, now] {
        return present(session, Refusal::invalid).and_then([handle, document, now](rasm_rhino_session& held) {
            return build_from([&held, now](const std::shared_ptr<scene::List>& list, const CRhinoDoc& target) { return input::gizmo(*held.scene, list, target, now); },
                              held.scene->lists.find(handle),
                              document_of(document));
        });
    });
}

extern "C" rasm_rhino_status rasm_rhino_ui_object_add(rasm_rhino_session* session, rasm_rhino_handle list, const rasm_rhino_overlay* overlay, rasm_rhino_handle* host) noexcept {
    const scene::Clock::time_point now = scene::Clock::now();
    const double uptime_seconds = NSProcessInfo.processInfo.systemUptime;
    return boundary(borrowed(host), [session, list, overlay, now, uptime_seconds] -> std::expected<rasm_rhino_handle, Refusal> {
        return build_from(
            [list, now, uptime_seconds](rasm_rhino_session& active, const rasm_rhino_overlay& spec) { return ui::add_ui_object(*active.scene, *active.ui, list, spec, now, uptime_seconds); },
            present(session, Refusal::invalid),
            present(overlay, Refusal::invalid));
    });
}

extern "C" rasm_rhino_status rasm_rhino_ui_object_focus(rasm_rhino_session* session, uint32_t document) noexcept {
    const scene::Clock::time_point now = scene::Clock::now();
    return boundary([session, document, now] -> std::expected<void, Refusal> {
        return present(session, Refusal::invalid).and_then([document, now](rasm_rhino_session& active) { return ui::focus_ui_object(*active.scene, *active.ui, document, now); });
    });
}

extern "C" rasm_rhino_status rasm_rhino_widgets_object_add(rasm_rhino_session* session, rasm_rhino_handle list, const rasm_rhino_object_host* object_host, rasm_rhino_handle* host) noexcept {
    return boundary(borrowed(host), [session, list, object_host] {
        return build_from([list](rasm_rhino_session& held, const rasm_rhino_object_host& spec) { return widgets::add_object(*held.scene, *held.widgets, *held.grips, list, spec); },
                          present(session, Refusal::invalid),
                          present(object_host, Refusal::invalid));
    });
}

extern "C" rasm_rhino_status rasm_rhino_widgets_phantom_object_add(rasm_rhino_session* session, rasm_rhino_handle list, uint32_t document, rasm_rhino_handle* host) noexcept {
    return boundary(borrowed(host), [session, list, document] {
        return present(session, Refusal::invalid).and_then([list, document](rasm_rhino_session& held) { return widgets::add_phantom(*held.scene, *held.widgets, *held.grips, list, document); });
    });
}

extern "C" rasm_rhino_status rasm_rhino_grips_enable(rasm_rhino_session* session, rasm_rhino_handle list, rasm_rhino_object object, rasm_rhino_handle* host) noexcept {
    const scene::Clock::time_point now = scene::Clock::now();
    return boundary(borrowed(host), [session, list, object, now] {
        return present(session, Refusal::invalid).and_then([list, object, now](rasm_rhino_session& held) { return grips::attach_grips(*held.scene, *held.grips, list, object, now); });
    });
}

}
