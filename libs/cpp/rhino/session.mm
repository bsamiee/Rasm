#include "session.h"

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
#include <stop_token>
#include <utility>

#include "arguments.hpp"
#include "boundary.hpp"
#include "buffers.h"
#include "callbacks.hpp"
#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/overloaded.hpp"
#include "errors.h"
#include "errors.hpp"
#include "geometry.h"
#include "identities.h"
#include "identities.hpp"
#include "pixels.h"
#include "registrations.hpp"
#include "rhino/document/history.h"
#include "rhino/document/leases.hpp"
#include "rhino/document/snapshots.h"
#include "rhino/events/events.h"
#include "rhino/events/watchers.hpp"
#include "rhino/interface_digest.h"
#include "rhino/render/contents.h"
#include "rhino/render/holds.hpp"
#include "rhino/render/realtime.h"
#include "rhino/render/realtime.hpp"
#include "rhino/shading/leases.hpp"
#include "rhino/shading/shadings.hpp"
#include "rhino/shading/surfaces.h"
#include "rhino/viewport/captures.hpp"
#include "rhino/viewport/displays.hpp"
#include "rhino/viewport/drawings.h"
#include "rhino/viewport/picks.h"
#include "rhino/viewport/picks.hpp"
#include "rhino/viewport/pipelines.h"
#include "rhino/viewport/settings.h"
#include "rhino/views.h"
#include "rhino/widgets/hosts/hosts.h"
#include "rhino/widgets/hosts/hosts.hpp"
#include "rhino/widgets/hosts/interactions.hpp"
#include "rhino/widgets/interaction/gestures.hpp"
#include "rhino/widgets/lists.h"
#include "rhino/widgets/lists/lists.hpp"
#include "rhino/widgets/lists/scenes.hpp"
#include "rhino/widgets/lists/values.hpp"
#include "rhino/widgets/primitives/apertures.hpp"
#include "rhino/widgets/styles/transitions.hpp"
#include "threads.hpp"

using data::outcomes::borrowed;
using data::outcomes::Overloaded;

namespace rhino::session {

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Session final : values::Protected_region::Retire_node {
    std::stop_source closing{};
    const std::unique_ptr<rhino::document::Leases> document;
    const std::unique_ptr<rhino::events::Watchers> events;
    const std::unique_ptr<rhino::render::Display_updates> render;
    const std::unique_ptr<rhino::render::Realtime_modes> realtime;
    const std::shared_ptr<rhino::viewport::Displays> viewport;
    const std::unique_ptr<rhino::shading::Shadings> shading;
    const std::unique_ptr<rhino::widgets::State> widgets;

    explicit Session(const ON_UUID& product);
    ~Session() noexcept;
};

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
      realtime{std::make_unique<rhino::render::Realtime_modes>(reserve_pools(rhino::render::Realtime_modes::pool_count), closing.get_token())},
      viewport{std::make_shared<rhino::viewport::Displays>(reserve_pools(rhino::viewport::Displays::pool_count), closing.get_token())},
      shading{std::make_unique<rhino::shading::Shadings>(reserve_pools(rhino::shading::Shadings::pool_count), closing.get_token())},
      widgets{std::make_unique<rhino::widgets::State>(product, viewport, reserve_pools(rhino::widgets::State::pool_count))} {}

Session::~Session() noexcept = default;

namespace {

auto release(Session& session, rhino_handle handle) -> std::expected<void, values::Rhino_error> {
    const auto otherwise = [handle](auto& component [[clang::lifetimebound]]) {
        return [&component, handle](
                   values::Rhino_error refusal) { return refusal == values::Rhino_error::mismatched ? component.release(handle) : std::expected<void, values::Rhino_error>{std::unexpected{refusal}}; };
    };
    return session.document->release(handle)
        .or_else(otherwise(*session.events))
        .or_else(otherwise(*session.render))
        .or_else(otherwise(*session.realtime))
        .or_else(otherwise(*session.viewport))
        .or_else(otherwise(*session.shading))
        .or_else(otherwise(*session.widgets));
}

constexpr Overloaded session_member{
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

extern "C" rhino_status rhino_session_open(rhino_uuid product, rhino_session* _Nullable* _Nonnull session) noexcept {
    return values::boundary(borrowed(session), [id = std::bit_cast<ON_UUID>(product)] {
        return values::all(values::require_main_thread(),
            values::require(RhinoSdkVersion() == RHINO_SDK_VERSION && RhinoSdkServiceRelease() >= RHINO_SDK_SERVICE_RELEASE, values::Rhino_error::unsupported),
            values::require(!ON_UuidIsNil(id), values::Rhino_error::invalid))
            .and_then(values::Protected_region::prepare)
            .transform([&id] { return Sessions::open(id); });
    });
}

extern "C" void rhino_session_close(rhino_session* _Nullable session) noexcept {
    values::contain([session] { Sessions::close(session); });
}

extern "C" rhino_status rhino_session_release(rhino_session* session, rhino_handle handle) noexcept { return entry(session, std::bind_back(release, handle)); }

// --- [DOCUMENT_STATE]

extern "C" rhino_status rhino_snapshot_temporary_save(rhino_session* session, uint32_t document, rhino_handle* handle) noexcept {
    return entry<&Session::document>(session, borrowed(handle), std::bind_back(&document::Leases::save_snapshot, document));
}

extern "C" rhino_status rhino_snapshot_temporary_restore(rhino_session* session, rhino_handle handle) noexcept {
    return entry<&Session::document>(session, std::bind_back(&document::Leases::restore_snapshot, handle));
}

extern "C" rhino_status rhino_history_recording_pause(rhino_session* session, uint32_t document, rhino_handle* handle) noexcept {
    return entry<&Session::document>(session, borrowed(handle), std::bind_back(&document::Leases::pause_history, document));
}

// --- [EVENTS]

extern "C" rhino_status rhino_main_loop_hold_add(rhino_session* session, rhino_handle* handle) noexcept {
    return entry<&Session::events>(session, borrowed(handle), &events::Watchers::continue_main_loop);
}

extern "C" rhino_status rhino_watch_register(rhino_session* session, const rhino_watch* watch, rhino_watch_callbacks callbacks, rhino_handle* handle) noexcept {
    return entry<&Session::events>(session, borrowed(handle), std::bind_back(&events::Watchers::watch, callbacks), borrowed(watch));
}

// --- [RENDER_UPDATES]

extern "C" rhino_status rhino_content_hold_add(rhino_session* session, int32_t expected_changes, bool wait_cursor, rhino_handle* handle) noexcept {
    return entry<&Session::render>(session, borrowed(handle), std::bind_back(&render::Display_updates::begin, expected_changes, wait_cursor));
}

// --- [REALTIME_MODES]

extern "C" rhino_status rhino_realtime_mode_register(rhino_session* session, const rhino_realtime_mode* mode, rhino_realtime_callbacks callbacks, rhino_handle* handle) noexcept {
    return entry<&Session::realtime>(session, borrowed(handle), std::bind_back(&render::Realtime_modes::add, callbacks), borrowed(mode));
}

extern "C" rhino_status rhino_realtime_state_set(rhino_session* session, rhino_handle mode, uint32_t instance, const rhino_realtime_state* state) noexcept {
    return entry<&Session::realtime>(session, std::bind_back(&render::Realtime_modes::show, mode, instance), borrowed(state));
}

// --- [DRAWINGS]

extern "C" rhino_status rhino_drawing_add(rhino_session* session, const rhino_drawing* drawing, rhino_handle* handle) noexcept {
    return entry<&Session::viewport>(session, borrowed(handle), viewport::add_drawing, borrowed(drawing));
}

extern "C" rhino_status rhino_drawing_draw(rhino_session* session, CRhinoDisplayPipeline* pipeline, rhino_handle handle, rhino_region destination) noexcept {
    return entry<&Session::viewport>(
        session, [handle, destination](const viewport::Displays& held, CRhinoDisplayPipeline& target) { return viewport::draw(held, target, handle, destination); }, borrowed(pipeline));
}

// --- [PIPELINES]

extern "C" rhino_status rhino_pipeline_register(rhino_session* session, const rhino_pipeline* pipeline, rhino_pipeline_callbacks callbacks, rhino_handle* handle) noexcept {
    return entry<&Session::viewport>(session, borrowed(handle), std::bind_back(viewport::register_pipeline, callbacks), borrowed(pipeline));
}

extern "C" rhino_status rhino_frame_start_add(rhino_session* session, rhino_frame_start_callbacks callbacks, rhino_handle* handle) noexcept {
    return entry<&Session::viewport>(session, borrowed(handle), std::bind_back(viewport::add_frame_start, callbacks));
}

extern "C" rhino_status rhino_viewport_settings_add(rhino_session* session, const rhino_viewport_settings* settings, rhino_handle* handle) noexcept {
    return entry<&Session::viewport>(session, borrowed(handle), viewport::apply_settings, borrowed(settings));
}

// --- [LISTS]

extern "C" rhino_status rhino_display_list_add(
    rhino_session* session, const rhino_display_list* list, rhino_display_callbacks callbacks, rhino_handle* handle, rhino_refused_row* _Nullable refused) noexcept {
    const auto detail = borrowed(refused);
    std::ranges::fill(detail, rhino_refused_row{});
    return entry<&Session::widgets, &widgets::State::scene>(
        session,
        borrowed(handle),
        [callbacks, detail](widgets::Scene& held, const rhino_display_list& spec) {
            return values::require_callbacks(callbacks).and_then([&] { return widgets::add_list(held, spec, callbacks, widgets::Clock::now(), detail); });
        },
        borrowed(list));
}

extern "C" rhino_status rhino_display_list_define(rhino_session* session, rhino_handle handle, const rhino_display_list* list, rhino_refused_row* _Nullable refused) noexcept {
    const auto detail = borrowed(refused);
    std::ranges::fill(detail, rhino_refused_row{});
    return entry<&Session::widgets, &widgets::State::scene>(
        session, [handle, detail](widgets::Scene& held, const rhino_display_list& spec) { return widgets::define_list(held, handle, spec, widgets::Clock::now(), detail); }, borrowed(list));
}

extern "C" rhino_status rhino_display_list_values_set(rhino_session* session, rhino_handle handle, uint32_t first, const double* _Nullable values, size_t count, rhino_transition transition) noexcept {
    return entry<&Session::widgets, &widgets::State::scene>(session, [=](const widgets::Scene& held) {
        return values::build_from(
            [first](
                const std::shared_ptr<widgets::List>& list, std::span<const double> taken, const rhino_transition& eased) { return widgets::ease(*list, first, taken, eased, widgets::Clock::now()); },
            held.lists.copy(handle),
            values::elements_of(values, count),
            widgets::transition_of(transition));
    });
}

extern "C" rhino_status rhino_display_list_samples_set(rhino_session* session, rhino_handle handle, const rhino_value_samples* samples) noexcept {
    return entry<&Session::widgets, &widgets::State::scene>(
        session,
        [handle](const widgets::Scene& held, const rhino_value_samples& stated) {
            return held.lists.copy(handle).and_then([&](const std::shared_ptr<widgets::List>& list) { return widgets::set_samples(*list, stated, widgets::Clock::now()); });
        },
        borrowed(samples));
}

extern "C" rhino_status rhino_display_list_bounds_read(rhino_session* session, rhino_handle handle, uint32_t document, rhino_uuid viewport, rhino_bounding_box* bounds) noexcept {
    return entry<&Session::widgets, &widgets::State::scene>(session, borrowed(bounds), std::bind_back(widgets::read_bounds, handle, document, viewport, widgets::Clock::now()));
}

extern "C" rhino_status rhino_display_list_presentation_read(rhino_session* session, rhino_handle handle, uint32_t document, rhino_uuid viewport, rhino_display_presentation* presentation) noexcept {
    return entry<&Session::widgets, &widgets::State::scene>(session, borrowed(presentation), std::bind_back(widgets::read_presentation, handle, document, viewport));
}

extern "C" rhino_status rhino_display_list_cancel(rhino_session* session, rhino_handle handle, uint64_t hold) noexcept {
    return entry<&Session::widgets>(session, [handle, hold](widgets::State& held) {
        return held.scene->lists.copy(handle).and_then([&](const std::shared_ptr<widgets::List>& list) { return widgets::interrupt(*held.overlays, list, hold, widgets::Clock::now()); });
    });
}

extern "C" rhino_status rhino_display_list_apertures_set(rhino_session* session, rhino_handle handle, CRhinoDisplayPipeline* pipeline, const rhino_display_apertures* apertures) noexcept {
    return entry<&Session::widgets, &widgets::State::scene>(
        session,
        [handle](widgets::Scene& held, CRhinoDisplayPipeline& target, const rhino_display_apertures& stated) {
            return values::build_from(
                [&](std::span<const rhino_display_aperture> rows, std::span<const rhino_display_aperture_vertex> vertices) {
                    return widgets::set_apertures(held, handle, stated.definition, target, stated.stage, rows, vertices, widgets::Clock::now());
                },
                values::elements_of(stated.rows, stated.row_count),
                values::elements_of(stated.vertices, stated.vertex_count));
        },
        borrowed(pipeline),
        borrowed(apertures));
}

extern "C" rhino_status rhino_display_list_draw(rhino_session* session, rhino_handle handle, CRhinoDisplayPipeline* pipeline) noexcept {
    return entry<&Session::widgets, &widgets::State::scene>(
        session, [handle](widgets::Scene& held, CRhinoDisplayPipeline& target) { return widgets::draw_list(held, handle, target, widgets::Clock::now()); }, borrowed(pipeline));
}

extern "C" rhino_status rhino_display_list_drag(rhino_session* session, rhino_handle handle, uint32_t document) noexcept {
    return entry<&Session::widgets, &widgets::State::scene>(session, [handle, document](widgets::Scene& held) {
        return values::build_from([&held](std::shared_ptr<widgets::List> list, const CRhinoDoc& target) { return widgets::gizmo(held, std::move(list), target, widgets::Clock::now()); },
            held.lists.copy(handle),
            values::document_of(document));
    });
}

// --- [PICKS]

extern "C" rhino_status rhino_pick_filter_register(rhino_session* session, const rhino_pick_filter* filter, rhino_pick_filter_callbacks callbacks, rhino_handle* handle) noexcept {
    return entry<&Session::widgets, &widgets::State::filters>(session, borrowed(handle), std::bind_back(&viewport::Pick_filters::add, callbacks), borrowed(filter));
}

// --- [HOSTS]

extern "C" rhino_status rhino_host_add(rhino_session* session, const rhino_host* host, rhino_handle* handle) noexcept {
    return entry<&Session::widgets>(session, borrowed(handle), std::bind_back(widgets::add, widgets::Clock::now()), borrowed(host));
}

extern "C" rhino_status rhino_host_split(rhino_session* session, rhino_handle host, const rhino_view_side* side) noexcept {
    return entry<&Session::widgets, &widgets::State::scene>(
        session,
        [host](widgets::Scene& scene, const rhino_view_side& stated) {
            return values::build_from([](const std::shared_ptr<widgets::Host>& held, const viewport::Side& next) { return held->split(next); }, scene.hosts.copy(host), viewport::Side::of(stated));
        },
        borrowed(side));
}

extern "C" rhino_status rhino_host_focus(rhino_session* session, uint32_t document) noexcept {
    return entry<&Session::widgets>(session, std::bind_back(widgets::focus, document, widgets::Clock::now()));
}

extern "C" rhino_status rhino_host_lists_read(rhino_session* session, rhino_object object, rhino_rows handles) noexcept {
    return entry<&Session::widgets>(
        session,
        [object](widgets::State& held, const rhino_rows& receiver) {
            return values::object_of(object).transform([&](const CRhinoObject& found) { values::deliver(receiver, widgets::widgets_of(held, found)); });
        },
        values::receiver_of(handles));
}

// --- [SHADING]

extern "C" rhino_status rhino_shading_register(rhino_session* session, uint32_t document, rhino_shading_flags flags, rhino_shading_callbacks callbacks, rhino_handle* shading) noexcept {
    return entry<&Session::shading>(session, borrowed(shading), std::bind_back(shading::add_shading, document, flags, callbacks));
}

extern "C" rhino_status rhino_shading_surfaces_set(rhino_session* session, rhino_handle shading, const rhino_shaded_surface* _Nullable surfaces, size_t count) noexcept {
    return entry<&Session::shading>(session, std::bind_back(shading::set_surfaces, shading, surfaces, count));
}

extern "C" rhino_status rhino_shading_environment_set(rhino_session* session, rhino_handle shading, const rhino_shading_environment* _Nullable environment) noexcept {
    return entry<&Session::shading>(session, std::bind_back(shading::set_environment, shading, environment));
}

extern "C" rhino_status rhino_shading_lease_open(rhino_session* session, rhino_handle shading, rhino_uuid viewport, rhino_shading_view* view, rhino_shading_lease* _Nullable* _Nonnull lease) noexcept {
    return entry<&Session::shading>(
        session, borrowed(lease), [shading, viewport](const shading::Shadings& held, rhino_shading_view& seen) { return shading::open_lease(held, shading, viewport, seen); }, borrowed(view));
}

}
