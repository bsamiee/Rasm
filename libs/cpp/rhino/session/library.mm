#include "rhino/session/library.h"

#include <ankerl/unordered_dense.h>
#include <magic_enum/magic_enum.hpp>
#include <rhinoSdkPlugInDeclare.h>

#include <algorithm>
#include <array>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <memory>
#include <optional>
#include <span>
#include <type_traits>
#include <utility>

#include "rhino/document/holds.hpp"
#include "rhino/events/events.h"
#include "rhino/events/watchers.hpp"
#include "rhino/interactive/gestures/transforms.hpp"
#include "rhino/interactive/hosts/attachments.h"
#include "rhino/interactive/hosts/attachments.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/picks.h"
#include "rhino/interactive/picks.hpp"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/render/holds.hpp"
#include "rhino/session/display.h"
#include "rhino/session/session.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/buffers.h"
#include "rhino/values/callbacks.hpp"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.h"
#include "rhino/values/host.hpp"
#include "rhino/values/identities.h"
#include "rhino/values/pixels.h"
#include "rhino/values/registrations.hpp"
#include "rhino/viewport/displays.hpp"
#include "rhino/viewport/drawings.h"
#include "rhino/viewport/pipelines.h"
#include "rhino/viewport/realtime.h"

namespace {

// --- [MODELS] --------------------------------------------------------------------------

template <auto... Members>
struct Pools {
    static constexpr auto ends = [] consteval {
        constexpr std::array counts{std::remove_reference_t<decltype(*(std::declval<rhino_session&>().*Members))>::pool_count...};
        return [&]<std::size_t... At>(std::index_sequence<At...>) { return std::array{std::ranges::fold_left(std::span{counts}.template first<At + 1U>(), std::uint32_t{}, std::plus{})...}; }(
                   std::make_index_sequence<counts.size()>{});
    }();

    template <auto Member>
    consteval auto offset() const -> std::uint32_t {
        constexpr std::array matches{std::same_as<std::integral_constant<decltype(Member), Member>, std::integral_constant<decltype(Members), Members>>...};
        static_assert(std::ranges::count(matches, true) == 1);
        constexpr auto index = std::ranges::distance(matches.begin(), std::ranges::find(matches, true));
        return index == 0 ? 0U : ends[static_cast<std::size_t>(index - 1)];
    }

    auto operator()(rhino_session& session, rhino_handle handle) const -> std::expected<void, rhino::values::Rhino_error> {
        static constexpr std::array dispatch{+[](rhino_session& held, rhino_handle key) static { return (held.*Members)->release(key); }...};
        const auto index = handle.pool - session.first_pool;
        return rhino::values::require(index < ends.back(), rhino::values::Rhino_error::mismatched).and_then([&] {
            const auto owner = std::ranges::upper_bound(ends, index);
            return dispatch[static_cast<std::size_t>(owner - ends.begin())](session, handle);
        });
    }
};

constexpr Pools<&rhino_session::document, &rhino_session::events, &rhino_session::render, &rhino_session::viewport, &rhino_session::interactive> pools{};

}

// --- [SERVICES] ------------------------------------------------------------------------

rhino_session::rhino_session(const ON_UUID& product, std::uint32_t first)
    : document{std::make_unique<rhino::document::Holds>(first + pools.offset<&rhino_session::document>())},
      events{std::make_unique<rhino::events::Watchers>(product, first + pools.offset<&rhino_session::events>())},
      render{std::make_unique<rhino::render::Holds>(first + pools.offset<&rhino_session::render>())},
      viewport{std::make_shared<rhino::viewport::Displays>(first + pools.offset<&rhino_session::viewport>())},
      interactive{std::make_unique<rhino::interactive::State>(product, viewport, first + pools.offset<&rhino_session::interactive>())},
      first_pool{first} {}

rhino_session::~rhino_session() noexcept = default;

namespace rhino::session {

namespace {

class Sessions {
public:
    static auto open(const ON_UUID& product) -> std::expected<std::uintptr_t, values::Rhino_error> {
        auto& sessions = registry();
        const auto reserved = sessions.gate_.run([&] -> std::expected<std::uint32_t, values::Rhino_error> {
            const auto next = sessions.next_pool_ + decltype(pools)::ends.back();
            return values::require(std::in_range<std::uint32_t>(next - 1U), values::Rhino_error::out_of_range).transform([&] {
                return static_cast<std::uint32_t>(std::exchange(sessions.next_pool_, next));
            });
        });
        return reserved.transform([&](std::uint32_t first) {
            const auto owner = std::make_shared<rhino_session>(product, first);
            const auto identity = static_cast<std::uintptr_t>(first);
            sessions.gate_.run([&] { sessions.live_.emplace(identity, owner); });
            return identity;
        });
    }

    static auto pin(std::optional<std::uintptr_t> key) -> std::expected<std::shared_ptr<rhino_session>, values::Rhino_error> {
        return values::present(key, values::Rhino_error::invalid).and_then([](std::uintptr_t address) static {
            const auto thread = values::require_main_thread();
            auto& sessions = registry();
            return sessions.gate_.run([&] {
                const auto found = sessions.live_.find(address);
                return values::require(found != sessions.live_.end(), values::Rhino_error::missing).and_then([&thread] { return thread; }).transform([&] { return found->second; });
            });
        });
    }

    static auto close(std::uintptr_t key) -> void {
        auto& sessions = registry();
        auto closed = sessions.gate_.run([&] { return sessions.live_.extract(key); });
        std::ranges::for_each(closed, [](auto& entry) static {
            auto& owner = entry.second;
            owner->events->close();
            owner->interactive->close();
            values::Protected_region::end(std::move(owner));
        });
    }

private:
    static auto registry() -> Sessions& {
        [[clang::no_destroy]] static Sessions sessions;
        return sessions;
    }

    std::uint64_t next_pool_{1U};
    ankerl::unordered_dense::map<std::uintptr_t, std::shared_ptr<rhino_session>> live_{};
    values::Unfair_lock gate_{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto session_key_of = [](const rhino_session* _Nullable session) static noexcept -> std::optional<std::uintptr_t> {
    return session == nullptr ? std::nullopt : std::optional{std::bit_cast<std::uintptr_t>(session)};
};

constexpr values::Overloaded reach{
    [](this const auto&, auto& owner [[clang::lifetimebound]]) -> auto& { return owner; },
    [](this const auto& self, auto& owner [[clang::lifetimebound]], auto member, auto... rest) -> auto& { return self(*(owner.*member), rest...); }
};

template <auto... Path, typename Work>
auto with_session(std::optional<std::uintptr_t> key, Work&& work [[clang::lifetimebound]]) noexcept {
    return [key, &work](auto&... inputs) {
        return Sessions::pin(key).and_then([&](const std::shared_ptr<rhino_session>& held) { return std::invoke(std::forward<Work>(work), reach(*held, Path...), inputs...); });
    };
}

template <auto... Path, typename... Lent, typename Work>
auto entry(std::optional<std::uintptr_t> key, Work&& work, std::optional<Lent&>... lent) noexcept -> rhino_status {
    const values::Protected_region region;
    return values::boundary(with_session<Path...>(key, std::forward<Work>(work)), lent...);
}

template <auto... Path, typename Out, typename... Lent, typename Work>
auto entry(std::optional<std::uintptr_t> key, std::optional<Out&> out, Work&& work, std::optional<Lent&>... lent) noexcept -> rhino_status {
    const values::Protected_region region;
    return values::boundary(out, with_session<Path...>(key, std::forward<Work>(work)), lent...);
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

// --- [LIBRARY]

extern "C" rhino_status rhino_interface_verify(uint64_t digest) noexcept { return values::status_of(values::require(digest == RHINO_INTERFACE_DIGEST, values::Rhino_error::unsupported)); }

extern "C" rhino_status rhino_open(rhino_uuid product, rhino_session* _Nullable* _Nonnull session) noexcept {
    return values::boundary(
        [id = std::bit_cast<ON_UUID>(product)](rhino_session*& opened) {
            opened = nullptr;
            return values::require_main_thread()
                .and_then([] { return values::require(RhinoSdkVersion() == RHINO_SDK_VERSION && RhinoSdkServiceRelease() >= RHINO_SDK_SERVICE_RELEASE, values::Rhino_error::unsupported); })
                .and_then([&id] { return values::require(!ON_UuidIsNil(id), values::Rhino_error::invalid); })
                .and_then(values::Protected_region::prepare)
                .and_then([&id] { return Sessions::open(id); })
                .transform([&opened](std::uintptr_t identity) noexcept { opened = std::bit_cast<rhino_session*>(identity); });
        },
        values::borrowed(session));
}

extern "C" void rhino_close(rhino_session* _Nullable session) noexcept {
    values::contain([session] { std::ranges::for_each(session_key_of(session), Sessions::close); });
}

extern "C" rhino_status rhino_release(rhino_session* session, rhino_handle handle) noexcept { return entry(session_key_of(session), std::bind_back(pools, handle)); }

// --- [DOCUMENTS]

extern "C" rhino_status rhino_documents_read(rhino_documents* documents) noexcept {
    return values::boundary(values::borrowed(documents), [] static {
        return values::require_main_thread().transform(
            [] static { return rhino_documents{.modeless = CRhinoDoc::ModelessUserInterfaceDocSerialNumber(), .target = CRhinoDoc::TargetDocSerialNumber()}; });
    });
}

extern "C" rhino_status rhino_document_close(uint32_t document) noexcept {
    return values::boundary([=] {
        return document::document_at(document).and_then([=](const CRhinoDoc& held) { return values::require(held.IsClosing() || CRhinoDoc::CloseDocument(document), values::Rhino_error::declined); });
    });
}

// --- [HOLDS]

extern "C" rhino_status rhino_hold_add(rhino_session* session, const rhino_hold* hold, rhino_handle* handle) noexcept {
    return entry(
        session_key_of(session),
        values::borrowed(handle),
        [](rhino_session& held, const rhino_hold& asked) static {
            return values::visit_enumerator(asked.kind,
                values::Overloaded{
                    [&](magic_enum::enum_constant<rhino_hold_kind_snapshot>) { return held.document->hold_snapshot(asked.data.document); },
                    [&](magic_enum::enum_constant<rhino_hold_kind_history_recording>) { return held.document->pause_history(asked.data.document); },
                    [&](magic_enum::enum_constant<rhino_hold_kind_content_changes>) { return held.render->pause(asked.data.contents.expected_changes, asked.data.contents.wait_cursor); },
                    [&](magic_enum::enum_constant<rhino_hold_kind_main_loop>) { return held.events->continue_main_loop(); }
                });
        },
        values::borrowed(hold));
}

extern "C" rhino_status rhino_hold_restore(rhino_session* session, rhino_handle handle) noexcept {
    return entry<&rhino_session::document>(session_key_of(session), std::bind_back(&document::Holds::restore_snapshot_hold, handle));
}

// --- [WATCHES]

extern "C" rhino_status rhino_watch_register(rhino_session* session, const rhino_watch* watch, rhino_watch_callbacks callbacks, rhino_handle* handle) noexcept {
    return entry<&rhino_session::events>(session_key_of(session), values::borrowed(handle), std::bind_back(&events::Watchers::watch, callbacks), values::borrowed(watch));
}

// --- [DRAWINGS]

extern "C" rhino_status rhino_drawing_add(rhino_session* session, const rhino_drawing* drawing, rhino_handle* handle) noexcept {
    return entry<&rhino_session::viewport>(session_key_of(session), values::borrowed(handle), viewport::add_drawing, values::borrowed(drawing));
}

extern "C" rhino_status rhino_drawing_draw(rhino_session* session, void* pipeline, rhino_handle handle, rhino_region destination) noexcept {
    return entry<&rhino_session::viewport>(
        session_key_of(session),
        [handle, destination](viewport::Displays& held, CRhinoDisplayPipeline& target) { return viewport::draw(held, target, handle, destination); },
        values::borrowed(static_cast<CRhinoDisplayPipeline*>(pipeline)));
}

// --- [PIPELINES]

extern "C" rhino_status rhino_pipeline_register(rhino_session* session, const rhino_pipeline* pipeline, rhino_pipeline_callbacks callbacks, rhino_handle* handle) noexcept {
    return entry<&rhino_session::viewport>(session_key_of(session), values::borrowed(handle), std::bind_back(viewport::register_pipeline, callbacks), values::borrowed(pipeline));
}

extern "C" rhino_status rhino_frame_start_add(rhino_session* session, rhino_frame_start_callbacks callbacks, rhino_handle* handle) noexcept {
    return entry<&rhino_session::viewport>(session_key_of(session), values::borrowed(handle), std::bind_back(viewport::add_frame_start, callbacks));
}

extern "C" rhino_status rhino_realtime_mode_register(rhino_session* session, const rhino_realtime_mode* mode, rhino_realtime_callbacks callbacks, rhino_handle* handle) noexcept {
    return entry<&rhino_session::viewport>(session_key_of(session), values::borrowed(handle), std::bind_back(viewport::register_mode, callbacks), values::borrowed(mode));
}

extern "C" rhino_status rhino_realtime_state_set(rhino_session* session, rhino_handle mode, uint32_t instance, const rhino_realtime_state* state) noexcept {
    return entry<&rhino_session::viewport>(
        session_key_of(session),
        [mode, instance](viewport::Displays& held, const rhino_realtime_state& stated) { return viewport::set_mode_state(held, mode, instance, stated); },
        values::borrowed(state));
}

extern "C" rhino_status rhino_viewport_settings_add(rhino_session* session, const rhino_viewport_settings* settings, rhino_handle* handle) noexcept {
    return entry<&rhino_session::viewport>(session_key_of(session), values::borrowed(handle), viewport::apply_settings, values::borrowed(settings));
}

// --- [LISTS]

extern "C" rhino_status rhino_display_list_add(rhino_session* session, const rhino_display_list* list, rhino_display_callbacks callbacks, rhino_handle* handle) noexcept {
    return entry<&rhino_session::interactive, &interactive::State::scene>(
        session_key_of(session),
        values::borrowed(handle),
        [callbacks, now = interactive::scene::Clock::now()](interactive::scene::Scene& held, const rhino_display_list& spec) {
            return values::require_callbacks(callbacks).and_then([&held, &spec, callbacks, now] { return interactive::scene::add_list(held, spec, callbacks, now); });
        },
        values::borrowed(list));
}

extern "C" rhino_status rhino_display_list_define(rhino_session* session, rhino_handle handle, const rhino_display_list* list) noexcept {
    return entry<&rhino_session::interactive, &interactive::State::scene>(
        session_key_of(session),
        [handle, now = interactive::scene::Clock::now()](interactive::scene::Scene& held, const rhino_display_list& spec) { return interactive::scene::define_list(held, handle, spec, now); },
        values::borrowed(list));
}

extern "C" rhino_status rhino_display_list_refusal_read(rhino_session* session, const rhino_display_list* list, rhino_refused_row* refused) noexcept {
    return entry<&rhino_session::interactive, &interactive::State::scene>(session_key_of(session), values::borrowed(refused), interactive::scene::read_refusal, values::borrowed(list));
}

extern "C" rhino_status rhino_display_list_values_set(rhino_session* session, rhino_handle handle, uint32_t first, const double* _Nullable values, size_t count, rhino_transition transition) noexcept {
    const auto now = interactive::scene::Clock::now();
    return entry<&rhino_session::interactive, &interactive::State::scene>(session_key_of(session), [handle, first, values, count, transition, now](interactive::scene::Scene& held) {
        return values::elements_of(values, count).and_then([&](std::span<const double> taken) { return interactive::scene::set_list_values(held, handle, first, taken, transition, now); });
    });
}

extern "C" rhino_status rhino_display_list_bounds_read(rhino_session* session, rhino_handle handle, rhino_bounding_box* bounds) noexcept {
    return entry<&rhino_session::interactive, &interactive::State::scene>(
        session_key_of(session), values::borrowed(bounds), std::bind_back(interactive::scene::read_list_bounds, handle, interactive::scene::Clock::now()));
}

extern "C" rhino_status rhino_display_list_draw(rhino_session* session, rhino_handle handle, void* pipeline) noexcept {
    const auto now = interactive::scene::Clock::now();
    return entry<&rhino_session::interactive, &interactive::State::scene>(
        session_key_of(session),
        [handle, now](interactive::scene::Scene& held, CRhinoDisplayPipeline& target) { return interactive::scene::draw_list(held, handle, target, now); },
        values::borrowed(static_cast<CRhinoDisplayPipeline*>(pipeline)));
}

extern "C" rhino_status rhino_display_list_drag(rhino_session* session, rhino_handle handle, uint32_t document) noexcept {
    const auto now = interactive::scene::Clock::now();
    return entry<&rhino_session::interactive, &interactive::State::scene>(session_key_of(session), [handle, document, now](interactive::scene::Scene& held) {
        return values::build_from([&held, now](const std::shared_ptr<interactive::scene::List>& list, const CRhinoDoc& target) { return interactive::gestures::gizmo(held, list, target, now); },
            held.lists.find(handle),
            values::document_of(document));
    });
}

// --- [PICKS]

extern "C" rhino_status rhino_pick_filter_register(rhino_session* session, const rhino_pick_filter* filter, rhino_pick_filter_callbacks callbacks, rhino_handle* handle) noexcept {
    return entry<&rhino_session::interactive, &interactive::State::filters>(
        session_key_of(session), values::borrowed(handle), std::bind_back(&interactive::picks::Pick_filters::add, callbacks), values::borrowed(filter));
}

// --- [HOSTS]

extern "C" rhino_status rhino_host_add(rhino_session* session, rhino_handle list, const rhino_host* host, rhino_handle* handle) noexcept {
    const auto now = interactive::scene::Clock::now();
    return entry<&rhino_session::interactive>(
        session_key_of(session),
        values::borrowed(handle),
        [list, now](interactive::State& held, const rhino_host& described) { return interactive::hosts::add(held, list, described, now); },
        values::borrowed(host));
}

extern "C" rhino_status rhino_host_rebind(rhino_session* session, rhino_handle host, rhino_uuid from, rhino_uuid to) noexcept {
    return entry<&rhino_session::interactive>(session_key_of(session), std::bind_back(interactive::hosts::rebind, host, std::bit_cast<ON_UUID>(from), std::bit_cast<ON_UUID>(to)));
}

extern "C" rhino_status rhino_host_focus(rhino_session* session, uint32_t document) noexcept {
    return entry<&rhino_session::interactive>(session_key_of(session), std::bind_back(interactive::hosts::focus, document, interactive::scene::Clock::now()));
}

extern "C" rhino_status rhino_host_widgets_read(rhino_session* session, rhino_object object, rhino_rows handles) noexcept {
    return entry<&rhino_session::interactive>(
        session_key_of(session),
        [object](interactive::State& held, const rhino_rows& receiver) {
            return values::object_of(object).transform([&](const CRhinoObject& found) { values::deliver(receiver, interactive::hosts::widgets_of(held, found)); });
        },
        values::receiver_of(handles));
}

extern "C" rhino_status rhino_panel_visible(uint32_t document, rhino_uuid panel, bool selected, bool* visible) noexcept {
    return values::boundary(values::borrowed(visible), [=] {
        return values::require_main_thread().and_then([=] { return values::document_of(document); }).transform([=](const CRhinoDoc& doc) {
            return RhinoUiIsTabVisible(doc, std::bit_cast<ON_UUID>(panel), selected);
        });
    });
}

extern "C" rhino_status rhino_panel_open(uint32_t document, rhino_uuid panel, bool selected) noexcept {
    return values::boundary([=] {
        return values::require_main_thread().and_then([=] { return values::document_of(document); }).transform([=](const CRhinoDoc& doc) {
            RhinoUiShowDockbarTab(doc, std::bit_cast<ON_UUID>(panel), true, selected);
        });
    });
}

}
