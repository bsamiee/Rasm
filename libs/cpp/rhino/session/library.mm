#include "library.h"

#include <ankerl/unordered_dense.h>
#include <rhinoSdkPlugInDeclare.h>

#include <algorithm>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>

#include "interface.h"
#include "rhino/document/history.h"
#include "rhino/document/leases.hpp"
#include "rhino/document/snapshots.h"
#include "rhino/events/events.h"
#include "rhino/events/watchers.hpp"
#include "rhino/render/contents.h"
#include "rhino/render/holds.hpp"
#include "rhino/session/interface_digest.h"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/buffers.h"
#include "rhino/values/callbacks.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.h"
#include "rhino/values/identities.h"
#include "rhino/values/identities.hpp"
#include "rhino/values/pixels.h"
#include "rhino/values/registrations.hpp"
#include "rhino/values/threads.hpp"
#include "rhino/viewport/displays.hpp"
#include "rhino/viewport/drawings.h"
#include "rhino/viewport/picks.h"
#include "rhino/viewport/picks.hpp"
#include "rhino/viewport/pipelines.h"
#include "rhino/viewport/realtime.h"
#include "rhino/viewport/settings.h"
#include "rhino/widgets/drawing/evaluations.hpp"
#include "rhino/widgets/drawing/model.hpp"
#include "rhino/widgets/hosts/attachments.h"
#include "rhino/widgets/hosts/attachments.hpp"
#include "rhino/widgets/hosts/interactions.hpp"
#include "rhino/widgets/interaction/transforms.hpp"
#include "rhino/widgets/lists.h"
#include "session.hpp"

namespace rhino::session {

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

class Sessions {
public:
    static auto open(const ON_UUID& product) -> rhino_session* {
        const auto owner = std::make_shared<Session>(product);
        auto& sessions = registry();
        return sessions.gate_.run([&] {
            auto* const identity = std::bit_cast<rhino_session*>(++sessions.last_);
            sessions.live_.emplace(identity, owner);
            return identity;
        });
    }

    static auto pin(const rhino_session* _Nullable identity) -> std::expected<std::shared_ptr<Session>, values::Rhino_error> {
        return values::require(identity != nullptr, values::Rhino_error::invalid).and_then([identity] {
            auto& sessions = registry();
            return sessions.gate_.run([&] {
                const auto found = sessions.live_.find(identity);
                return values::all(values::require(found != sessions.live_.end(), values::Rhino_error::missing), values::require_main_thread()).transform([&] { return found->second; });
            });
        });
    }

    static auto close(const rhino_session* _Nullable identity) -> void {
        auto& sessions = registry();
        auto closed = sessions.gate_.run([&] { return sessions.live_.extract(identity); });
        std::ranges::for_each(closed, [](auto& entry) static {
            auto& owner = entry.second;
            static_cast<void>(owner->closing.request_stop());
            values::Protected_region::end(std::move(owner));
        });
    }

private:
    static auto registry() -> Sessions& {
        [[clang::no_destroy]] static Sessions sessions;
        return sessions;
    }

    std::uintptr_t last_{};
    ankerl::unordered_dense::map<const rhino_session*, std::shared_ptr<Session>> live_{};
    values::Unfair_lock gate_{};
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

auto reserve_pools(std::uint32_t count) -> std::uint32_t {
    static constinit std::uint32_t next{1U};
    const auto end = values::bounded_count<std::uint32_t>(std::uint64_t{next} + count).value();
    return std::exchange(next, end);
}

}

Session::Session(const ON_UUID& product)
    : document{std::make_unique<rhino::document::Leases>(reserve_pools(rhino::document::Leases::pool_count))},
      events{std::make_unique<rhino::events::Watchers>(product, reserve_pools(rhino::events::Watchers::pool_count), closing.get_token())},
      render{std::make_unique<rhino::render::Display_updates>(reserve_pools(rhino::render::Display_updates::pool_count))},
      viewport{std::make_shared<rhino::viewport::Displays>(reserve_pools(rhino::viewport::Displays::pool_count), closing.get_token())},
      widgets{std::make_unique<rhino::widgets::State>(product, viewport, reserve_pools(rhino::widgets::State::pool_count))} {}

Session::~Session() noexcept = default;

namespace {

auto release(Session& session, rhino_handle handle) -> std::expected<void, values::Rhino_error> {
    const auto otherwise = [handle](auto& component [[clang::lifetimebound]]) {
        return [&component, handle](
                   values::Rhino_error refusal) { return refusal == values::Rhino_error::mismatched ? component.release(handle) : std::expected<void, values::Rhino_error>{std::unexpected{refusal}}; };
    };
    return session.document->release(handle).or_else(otherwise(*session.events)).or_else(otherwise(*session.render)).or_else(otherwise(*session.viewport)).or_else(otherwise(*session.widgets));
}

constexpr values::Overloaded session_member{
    [](this const auto&, auto& owner [[clang::lifetimebound]]) -> auto& { return owner; },
    [](this const auto& self, auto& owner [[clang::lifetimebound]], auto member, auto... rest) -> auto& { return self(*(owner.*member), rest...); }
};

template <auto... Path, typename Work>
auto with_session(const rhino_session* _Nullable session, Work&& work [[clang::lifetimebound]]) noexcept {
    return [session, &work](auto&... inputs) {
        return Sessions::pin(session).and_then([&](const std::shared_ptr<Session>& live) { return std::invoke(std::forward<Work>(work), session_member(*live, Path...), inputs...); });
    };
}

template <auto... Path, typename... Lent, typename Work>
auto entry(const rhino_session* _Nullable session, Work&& work, std::optional<Lent&>... lent) noexcept -> rhino_status {
    const values::Protected_region region;
    return values::boundary(with_session<Path...>(session, std::forward<Work>(work)), lent...);
}

template <auto... Path, typename Out, typename... Lent, typename Work>
auto entry(const rhino_session* _Nullable session, std::optional<Out&> out, Work&& work, std::optional<Lent&>... lent) noexcept -> rhino_status {
    const values::Protected_region region;
    return values::boundary(out, with_session<Path...>(session, std::forward<Work>(work)), lent...);
}

}

// --- [INTERFACE]

extern "C" rhino_status rhino_interface_verify(uint64_t digest) noexcept { return values::status_of(values::require(digest == rhino_interface_digest, values::Rhino_error::unsupported)); }

// --- [SESSIONS]

extern "C" rhino_status rhino_open(rhino_uuid product, rhino_session* _Nullable* _Nonnull session) noexcept {
    return values::boundary(values::borrowed(session), [id = std::bit_cast<ON_UUID>(product)] {
        return values::all(values::require_main_thread(),
            values::require(RhinoSdkVersion() == RHINO_SDK_VERSION && RhinoSdkServiceRelease() >= RHINO_SDK_SERVICE_RELEASE, values::Rhino_error::unsupported),
            values::require(!ON_UuidIsNil(id), values::Rhino_error::invalid))
            .and_then(values::Protected_region::prepare)
            .transform([&id] { return Sessions::open(id); });
    });
}

extern "C" void rhino_close(rhino_session* _Nullable session) noexcept {
    values::contain([session] { Sessions::close(session); });
}

extern "C" rhino_status rhino_release(rhino_session* session, rhino_handle handle) noexcept { return entry(session, std::bind_back(release, handle)); }

// --- [DOCUMENT_STATE]

extern "C" rhino_status rhino_snapshot_hold_add(rhino_session* session, uint32_t document, rhino_handle* handle) noexcept {
    return entry<&Session::document>(session, values::borrowed(handle), std::bind_back(&document::Leases::save_snapshot, document));
}

extern "C" rhino_status rhino_snapshot_hold_restore(rhino_session* session, rhino_handle handle) noexcept {
    return entry<&Session::document>(session, std::bind_back(&document::Leases::restore_snapshot, handle));
}

extern "C" rhino_status rhino_history_hold_add(rhino_session* session, uint32_t document, rhino_handle* handle) noexcept {
    return entry<&Session::document>(session, values::borrowed(handle), std::bind_back(&document::Leases::pause_history, document));
}

// --- [EVENTS]

extern "C" rhino_status rhino_main_loop_hold_add(rhino_session* session, rhino_handle* handle) noexcept {
    return entry<&Session::events>(session, values::borrowed(handle), &events::Watchers::continue_main_loop);
}

extern "C" rhino_status rhino_watch_register(rhino_session* session, const rhino_watch* watch, rhino_watch_callbacks callbacks, rhino_handle* handle) noexcept {
    return entry<&Session::events>(session, values::borrowed(handle), std::bind_back(&events::Watchers::watch, callbacks), values::borrowed(watch));
}

extern "C" rhino_status rhino_watch_document_register(rhino_session* session, const rhino_watch* watch, uint32_t document, rhino_watch_callbacks callbacks, rhino_handle* handle) noexcept {
    return entry<&Session::events>(session, values::borrowed(handle), std::bind_back(&events::Watchers::watch_document, document, callbacks), values::borrowed(watch));
}

// --- [RENDER_UPDATES]

extern "C" rhino_status rhino_content_hold_add(rhino_session* session, int32_t expected_changes, bool wait_cursor, rhino_handle* handle) noexcept {
    return entry<&Session::render>(session, values::borrowed(handle), std::bind_back(&render::Display_updates::begin, expected_changes, wait_cursor));
}

// --- [DRAWINGS]

extern "C" rhino_status rhino_drawing_add(rhino_session* session, const rhino_drawing* drawing, rhino_handle* handle) noexcept {
    return entry<&Session::viewport>(session, values::borrowed(handle), viewport::add_drawing, values::borrowed(drawing));
}

extern "C" rhino_status rhino_drawing_draw(rhino_session* session, void* pipeline, rhino_handle handle, rhino_region destination) noexcept {
    return entry<&Session::viewport>(
        session,
        [handle, destination](const viewport::Displays& held, CRhinoDisplayPipeline& target) { return viewport::draw(held, target, handle, destination); },
        values::borrowed(static_cast<CRhinoDisplayPipeline*>(pipeline)));
}

// --- [PIPELINES]

extern "C" rhino_status rhino_pipeline_register(rhino_session* session, const rhino_pipeline* pipeline, rhino_pipeline_callbacks callbacks, rhino_handle* handle) noexcept {
    return entry<&Session::viewport>(session, values::borrowed(handle), std::bind_back(viewport::register_pipeline, callbacks), values::borrowed(pipeline));
}

extern "C" rhino_status rhino_frame_start_add(rhino_session* session, rhino_frame_start_callbacks callbacks, rhino_handle* handle) noexcept {
    return entry<&Session::viewport>(session, values::borrowed(handle), std::bind_back(viewport::add_frame_start, callbacks));
}

extern "C" rhino_status rhino_realtime_mode_register(rhino_session* session, const rhino_realtime_mode* mode, rhino_realtime_callbacks callbacks, rhino_handle* handle) noexcept {
    return entry<&Session::viewport>(session, values::borrowed(handle), std::bind_back(viewport::register_mode, callbacks), values::borrowed(mode));
}

extern "C" rhino_status rhino_realtime_state_set(rhino_session* session, rhino_handle mode, uint32_t instance, const rhino_realtime_state* state) noexcept {
    return entry<&Session::viewport>(
        session, [mode, instance](const viewport::Displays& held, const rhino_realtime_state& stated) { return viewport::set_mode_state(held, mode, instance, stated); }, values::borrowed(state));
}

extern "C" rhino_status rhino_viewport_settings_add(rhino_session* session, const rhino_viewport_settings* settings, rhino_handle* handle) noexcept {
    return entry<&Session::viewport>(session, values::borrowed(handle), viewport::apply_settings, values::borrowed(settings));
}

// --- [LISTS]

extern "C" rhino_status rhino_display_list_add(
    rhino_session* session, const rhino_display_list* list, rhino_display_callbacks callbacks, rhino_handle* handle, rhino_refused_row* _Nullable refused) noexcept {
    const auto detail = values::borrowed(refused);
    std::ranges::fill(detail, rhino_refused_row{});
    return entry<&Session::widgets, &widgets::State::scene>(
        session,
        values::borrowed(handle),
        [callbacks, detail](widgets::drawing::Scene& held, const rhino_display_list& spec) {
            return values::require_callbacks(callbacks).and_then([&] { return widgets::drawing::add_list(held, spec, callbacks, widgets::drawing::Clock::now(), detail); });
        },
        values::borrowed(list));
}

extern "C" rhino_status rhino_display_list_define(rhino_session* session, rhino_handle handle, const rhino_display_list* list, rhino_refused_row* _Nullable refused) noexcept {
    const auto detail = values::borrowed(refused);
    std::ranges::fill(detail, rhino_refused_row{});
    return entry<&Session::widgets, &widgets::State::scene>(
        session,
        [handle, detail](widgets::drawing::Scene& held, const rhino_display_list& spec) { return widgets::drawing::define_list(held, handle, spec, widgets::drawing::Clock::now(), detail); },
        values::borrowed(list));
}

extern "C" rhino_status rhino_display_list_values_set(
    rhino_session* session, rhino_handle handle, uint32_t first, const double* _Nullable values, size_t count, rhino_transition transition, const rhino_value_samples* _Nullable sampled) noexcept {
    return entry<&Session::widgets, &widgets::State::scene>(session, [handle, first, values, count, transition, sampled](widgets::drawing::Scene& held) {
        return values::elements_of(values, count).and_then([&](std::span<const double> taken) {
            return widgets::drawing::set_list_values(held, handle, first, taken, transition, widgets::drawing::Clock::now(), values::borrowed(sampled));
        });
    });
}

extern "C" rhino_status rhino_display_list_bounds_read(rhino_session* session, rhino_handle handle, rhino_bounding_box* bounds) noexcept {
    return entry<&Session::widgets, &widgets::State::scene>(session, values::borrowed(bounds), std::bind_back(widgets::drawing::read_list_bounds, handle, widgets::drawing::Clock::now()));
}

extern "C" rhino_status rhino_display_list_view_bounds_read(rhino_session* session, rhino_handle handle, uint32_t document, rhino_uuid viewport, rhino_bounding_box* bounds) noexcept {
    return entry<&Session::widgets, &widgets::State::scene>(
        session, values::borrowed(bounds), std::bind_back(widgets::drawing::read_view_bounds, handle, document, viewport, widgets::drawing::Clock::now()));
}

extern "C" rhino_status rhino_display_list_view_presentation_read(
    rhino_session* session, rhino_handle handle, uint32_t document, rhino_uuid viewport, rhino_display_presentation* presentation) noexcept {
    return entry<&Session::widgets, &widgets::State::scene>(session, values::borrowed(presentation), std::bind_back(widgets::drawing::read_view_presentation, handle, document, viewport));
}

extern "C" rhino_status rhino_display_list_interrupt(rhino_session* session, rhino_handle handle, uint64_t hold) noexcept {
    return entry<&Session::widgets>(session, [handle, hold](widgets::State& held) {
        return held.scene->lists.copy(handle).and_then(
            [&](const std::shared_ptr<widgets::drawing::List>& list) { return widgets::hosts::interrupt(*held.overlays, list, hold, widgets::drawing::Clock::now()); });
    });
}

extern "C" rhino_status rhino_display_list_apertures_set(rhino_session* session,
    rhino_handle handle,
    uint64_t definition,
    void* pipeline,
    rhino_pipeline_stage_flags stage,
    const rhino_display_aperture* _Nullable rows,
    size_t row_count,
    const rhino_display_aperture_vertex* _Nullable vertices,
    size_t vertex_count) noexcept {
    return entry<&Session::widgets, &widgets::State::scene>(
        session,
        [handle, stage, definition, rows, row_count, vertices, vertex_count](widgets::drawing::Scene& held, CRhinoDisplayPipeline& target) {
            return values::build_from(
                [&](std::span<const rhino_display_aperture> posed, std::span<const rhino_display_aperture_vertex> points) {
                    return widgets::drawing::set_apertures(held, handle, definition, target, stage, posed, points, widgets::drawing::Clock::now());
                },
                values::elements_of(rows, row_count),
                values::elements_of(vertices, vertex_count));
        },
        values::borrowed(static_cast<CRhinoDisplayPipeline*>(pipeline)));
}

extern "C" rhino_status rhino_display_list_draw(rhino_session* session, rhino_handle handle, void* pipeline) noexcept {
    return entry<&Session::widgets, &widgets::State::scene>(
        session,
        [handle](widgets::drawing::Scene& held, CRhinoDisplayPipeline& target) { return widgets::drawing::draw_list(held, handle, target, widgets::drawing::Clock::now()); },
        values::borrowed(static_cast<CRhinoDisplayPipeline*>(pipeline)));
}

extern "C" rhino_status rhino_display_list_drag(rhino_session* session, rhino_handle handle, uint32_t document) noexcept {
    return entry<&Session::widgets, &widgets::State::scene>(session, [handle, document](widgets::drawing::Scene& held) {
        return values::build_from(
            [&held](std::shared_ptr<widgets::drawing::List> list, const CRhinoDoc& target) { return widgets::interaction::gizmo(held, std::move(list), target, widgets::drawing::Clock::now()); },
            held.lists.copy(handle),
            values::document_of(document));
    });
}

// --- [PICKS]

extern "C" rhino_status rhino_pick_filter_register(rhino_session* session, const rhino_pick_filter* filter, rhino_pick_filter_callbacks callbacks, rhino_handle* handle) noexcept {
    return entry<&Session::widgets, &widgets::State::filters>(session, values::borrowed(handle), std::bind_back(&viewport::Pick_filters::add, callbacks), values::borrowed(filter));
}

// --- [HOSTS]

extern "C" rhino_status rhino_host_add(rhino_session* session, rhino_handle list, const rhino_host* host, rhino_handle* handle) noexcept {
    return entry<&Session::widgets>(
        session,
        values::borrowed(handle),
        [list](widgets::State& held, const rhino_host& described) { return widgets::hosts::add(held, list, described, widgets::drawing::Clock::now()); },
        values::borrowed(host));
}

extern "C" rhino_status rhino_host_rebind(rhino_session* session, rhino_handle host, rhino_uuid from, rhino_uuid to) noexcept {
    return entry<&Session::widgets, &widgets::State::scene>(
        session, [=](widgets::drawing::Scene& scene) { return scene.hosts.copy(host).and_then([&](const std::shared_ptr<widgets::drawing::Host>& held) { return held->rebind(from, to); }); });
}

extern "C" rhino_status rhino_host_focus(rhino_session* session, uint32_t document) noexcept {
    return entry<&Session::widgets>(session, std::bind_back(widgets::hosts::focus, document, widgets::drawing::Clock::now()));
}

extern "C" rhino_status rhino_host_widgets_read(rhino_session* session, rhino_object object, rhino_rows handles) noexcept {
    return entry<&Session::widgets>(
        session,
        [object](widgets::State& held, const rhino_rows& receiver) {
            return values::object_of(object).transform([&](const CRhinoObject& found) { values::deliver(receiver, widgets::hosts::widgets_of(held, found)); });
        },
        values::receiver_of(handles));
}

}
