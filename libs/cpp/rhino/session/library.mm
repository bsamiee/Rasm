#include "rhino/session/library.h"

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
#include <numeric>
#include <optional>
#include <span>
#include <tuple>
#include <type_traits>
#include <utility>
#include <vector>

#include "rhino/document/state.hpp"
#include "rhino/events/events.h"
#include "rhino/events/watchers.hpp"
#include "rhino/interactive/gestures/transforms.hpp"
#include "rhino/interactive/hosts/dispatch.hpp"
#include "rhino/interactive/hosts/hosts.h"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/picks.h"
#include "rhino/interactive/picks.hpp"
#include "rhino/interactive/scene/cache.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/render/state.hpp"
#include "rhino/session/display.h"
#include "rhino/session/session.hpp"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"
#include "rhino/values/registrations.hpp"
#include "rhino/values/retirement.hpp"
#include "rhino/viewport/drawings.h"
#include "rhino/viewport/pipelines.h"
#include "rhino/viewport/realtime.h"
#include "rhino/viewport/state.hpp"

namespace rhino::session {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Session_key : std::uintptr_t {};

constexpr auto session_key_of = [](const rasm_rhino_session* _Nullable session) static noexcept -> std::optional<Session_key> {
    return session == nullptr ? std::nullopt : std::optional{std::bit_cast<Session_key>(session)};
};

// --- [MODELS] --------------------------------------------------------------------------

template <auto Member>
struct Pool_group {
    static constexpr std::uint32_t count{std::remove_cvref_t<decltype(*(std::declval<rasm_rhino_session&>().*Member))>::pool_count};

    template <auto Other>
    static constexpr bool owns = std::same_as<std::integral_constant<decltype(Member), Member>, std::integral_constant<decltype(Other), Other>>;

    static auto release(rasm_rhino_session& session, rasm_rhino_handle handle) -> std::expected<void, values::Rhino_error> { return (session.*Member)->release(handle); }
};

}

}

// --- [SERVICES] ------------------------------------------------------------------------

rasm_rhino_session::rasm_rhino_session() noexcept = default;
rasm_rhino_session::~rasm_rhino_session() noexcept = default;

namespace rhino::session {

namespace {

struct Sessions {
    values::Unfair_lock gate;
    std::vector<std::shared_ptr<rasm_rhino_session>> live{};
    std::uint64_t next_pool{1U};

    auto find(Session_key key) noexcept {
        return std::ranges::find(live, std::optional{key}, [](const auto& session) static { return session_key_of(session.get()); });
    }

    [[clang::no_destroy]] static constinit Sessions open;
};

constinit Sessions Sessions::open{};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr values::Overloaded reach{
    [](this const auto&, auto& owner [[clang::lifetimebound]]) -> auto& { return owner; },
    [](this const auto& self, auto& owner [[clang::lifetimebound]], auto member, auto... rest) -> auto& { return self(*(owner.*member), rest...); }
};

constexpr auto pool_groups = std::tuple{
    Pool_group<&rasm_rhino_session::document>{},
    Pool_group<&rasm_rhino_session::events>{},
    Pool_group<&rasm_rhino_session::viewport>{},
    Pool_group<&rasm_rhino_session::interactive>{},
    Pool_group<&rasm_rhino_session::render>{}
};

constexpr auto pool_ends = std::apply(
    [](auto... group) static {
        const std::array counts{decltype(group)::count...};
        std::array<std::uint32_t, sizeof...(group)> ends{};
        std::inclusive_scan(counts.begin(), counts.end(), ends.begin());
        return auto(ends);
    },
    pool_groups);

constexpr auto release_group = std::apply([](auto... group) static { return std::array{&decltype(group)::release...}; }, pool_groups);

template <auto Member>
consteval auto pool_offset() -> std::uint32_t {
    constexpr auto owners = std::apply([](auto... group) static { return std::array{decltype(group)::template owns<Member>...}; }, pool_groups);
    static_assert(std::ranges::count(owners, true) == 1);
    const auto index = std::ranges::distance(owners.begin(), std::ranges::find(owners, true));
    return index == 0 ? 0U : pool_ends[static_cast<std::size_t>(index - 1)];
}

auto allocate_pool_block() -> std::expected<std::uint32_t, values::Rhino_error> {
    return Sessions::open.gate.run([] {
        const auto next = Sessions::open.next_pool + pool_ends.back();
        return values::require(std::in_range<std::uint32_t>(next - 1U), values::Rhino_error::out_of_range).transform([next] {
            return static_cast<std::uint32_t>(std::exchange(Sessions::open.next_pool, next));
        });
    });
}

auto publish_session(const ON_UUID& product, std::uint32_t first_pool) -> std::reference_wrapper<rasm_rhino_session> {
    const auto owner = std::make_shared<rasm_rhino_session>();
    owner->first_pool = first_pool;
    owner->document = std::make_unique<document::State>(first_pool + pool_offset<&rasm_rhino_session::document>());
    owner->events = std::make_unique<events::State>(product, first_pool + pool_offset<&rasm_rhino_session::events>());
    owner->render = std::make_unique<render::State>(first_pool + pool_offset<&rasm_rhino_session::render>());
    owner->viewport = std::make_shared<viewport::State>(first_pool + pool_offset<&rasm_rhino_session::viewport>());
    owner->interactive = std::make_shared<interactive::State>(product, owner->viewport, first_pool + pool_offset<&rasm_rhino_session::interactive>());
    Sessions::open.gate.run([&owner] { Sessions::open.live.push_back(owner); });
    return std::ref(*owner);
}

auto withdraw_session(Session_key session) -> std::shared_ptr<rasm_rhino_session> {
    return Sessions::open.gate.run([session] {
        const auto found = Sessions::open.find(session);
        auto withdrawn = found == Sessions::open.live.end() ? nullptr : std::move(*found);
        Sessions::open.live.erase(found, std::ranges::next(found, 1, Sessions::open.live.end()));
        return withdrawn;
    });
}

auto release_handle(rasm_rhino_session& session, rasm_rhino_handle handle) -> std::expected<void, values::Rhino_error> {
    const auto offset = handle.pool - session.first_pool;
    return values::require(offset < pool_ends.back(), values::Rhino_error::mismatched).and_then([&session, handle, offset] {
        const auto group = std::ranges::distance(pool_ends.begin(), std::ranges::upper_bound(pool_ends, offset));
        return release_group[static_cast<std::size_t>(group)](session, handle);
    });
}

auto pin_session(std::optional<Session_key> session) -> std::expected<std::shared_ptr<rasm_rhino_session>, values::Rhino_error> {
    return values::require(session.has_value(), values::Rhino_error::invalid).and_then([session] {
        return Sessions::open.gate.run([key = *session] {
            const auto found = Sessions::open.find(key);
            return values::require(found != Sessions::open.live.end(), values::Rhino_error::missing).and_then([] { return values::require_main_thread(); }).transform([&found] { return *found; });
        });
    });
}

template <auto... Path, typename Work>
auto with_session(std::optional<Session_key> session, Work&& work [[clang::lifetimebound]]) noexcept {
    return [session, &work](auto&... inputs) {
        return pin_session(session).and_then([&](const std::shared_ptr<rasm_rhino_session>& held) { return std::invoke(std::forward<Work>(work), reach(*held, Path...), inputs...); });
    };
}

template <auto... Path, typename... Lent, typename Work>
auto entry(std::optional<Session_key> session, Work&& work, std::optional<Lent&>... lent) noexcept -> rasm_rhino_status {
    const values::Protected_region region;
    return values::boundary(with_session<Path...>(session, std::forward<Work>(work)), lent...);
}

template <auto... Path, typename Out, typename... Lent, typename Work>
auto entry(std::optional<Session_key> session, std::optional<Out&> out, Work&& work, std::optional<Lent&>... lent) noexcept -> rasm_rhino_status {
    const values::Protected_region region;
    return values::boundary(out, with_session<Path...>(session, std::forward<Work>(work)), lent...);
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

// --- [LIBRARY]

extern "C" rasm_rhino_status rasm_rhino_interface_verify(uint64_t digest) noexcept {
    return values::status_of(values::require(digest == RASM_RHINO_INTERFACE_DIGEST, values::Rhino_error::unsupported));
}

extern "C" rasm_rhino_status rasm_rhino_open(rasm_rhino_uuid product, rasm_rhino_session* _Nullable* _Nonnull session) noexcept {
    return values::boundary(values::borrowed(session), [id = std::bit_cast<ON_UUID>(product)] {
        return values::require_main_thread()
            .and_then([] { return values::require(RhinoSdkVersion() == RHINO_SDK_VERSION && RhinoSdkServiceRelease() >= RHINO_SDK_SERVICE_RELEASE, values::Rhino_error::unsupported); })
            .and_then([&id] { return values::require(!ON_UuidIsNil(id), values::Rhino_error::invalid); })
            .and_then(values::Protected_region::prepare)
            .and_then(allocate_pool_block)
            .transform([&id](std::uint32_t first_pool) { return publish_session(id, first_pool); });
    });
}

extern "C" void rasm_rhino_close(rasm_rhino_session* _Nullable session) noexcept {
    values::contain([session] {
        auto closing = session_key_of(session).transform(withdraw_session).value_or(nullptr);
        std::ranges::for_each(values::borrowed(closing.get()), [](rasm_rhino_session& held) {
            held.events->close();
            held.interactive->close();
        });
        values::Protected_region::end(std::move(closing));
    });
}

extern "C" rasm_rhino_status rasm_rhino_release(rasm_rhino_session* session, rasm_rhino_handle handle) noexcept {
    return values::boundary(with_session(session_key_of(session), std::bind_back(release_handle, handle)));
}

// --- [HOLDS]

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
    return entry<&rasm_rhino_session::document>(session_key_of(session), std::bind_back(&document::State::restore_snapshot_hold, handle));
}

// --- [WATCHES]

extern "C" rasm_rhino_status rasm_rhino_watch_register(rasm_rhino_session* session, const rasm_rhino_watch* watch, rasm_rhino_watch_callbacks callbacks, rasm_rhino_handle* handle) noexcept {
    return entry<&rasm_rhino_session::events>(session_key_of(session), values::borrowed(handle), std::bind_back(&events::State::watch, callbacks), values::borrowed(watch));
}

// --- [DRAWINGS]

extern "C" rasm_rhino_status rasm_rhino_drawing_add(rasm_rhino_session* session, const rasm_rhino_drawing* drawing, rasm_rhino_handle* handle) noexcept {
    return entry<&rasm_rhino_session::viewport>(session_key_of(session), values::borrowed(handle), viewport::add_drawing, values::borrowed(drawing));
}

extern "C" rasm_rhino_status rasm_rhino_drawing_draw(rasm_rhino_session* session, void* pipeline, rasm_rhino_handle handle, rasm_rhino_region destination) noexcept {
    return entry<&rasm_rhino_session::viewport>(
        session_key_of(session),
        [handle, destination](viewport::State& held, CRhinoDisplayPipeline& target) { return viewport::draw(held, target, handle, destination); },
        values::borrowed(static_cast<CRhinoDisplayPipeline*>(pipeline)));
}

// --- [PIPELINES]

extern "C" rasm_rhino_status rasm_rhino_pipeline_register(
    rasm_rhino_session* session, const rasm_rhino_pipeline* pipeline, rasm_rhino_pipeline_callbacks callbacks, rasm_rhino_handle* handle) noexcept {
    return entry<&rasm_rhino_session::viewport>(session_key_of(session), values::borrowed(handle), std::bind_back(viewport::register_pipeline, callbacks), values::borrowed(pipeline));
}

extern "C" rasm_rhino_status rasm_rhino_realtime_mode_register(
    rasm_rhino_session* session, const rasm_rhino_realtime_mode* mode, rasm_rhino_realtime_callbacks callbacks, rasm_rhino_handle* handle) noexcept {
    return entry<&rasm_rhino_session::viewport>(session_key_of(session), values::borrowed(handle), std::bind_back(viewport::register_mode, callbacks), values::borrowed(mode));
}

extern "C" rasm_rhino_status rasm_rhino_realtime_state_set(rasm_rhino_session* session, rasm_rhino_handle mode, uint32_t instance, const rasm_rhino_realtime_state* state) noexcept {
    return entry<&rasm_rhino_session::viewport>(
        session_key_of(session),
        [mode, instance](viewport::State& held, const rasm_rhino_realtime_state& stated) { return viewport::set_mode_state(held, mode, instance, stated); },
        values::borrowed(state));
}

extern "C" rasm_rhino_status rasm_rhino_viewport_settings_add(rasm_rhino_session* session, const rasm_rhino_viewport_settings* settings, rasm_rhino_handle* handle) noexcept {
    return entry<&rasm_rhino_session::viewport>(session_key_of(session), values::borrowed(handle), viewport::apply_settings, values::borrowed(settings));
}

// --- [LISTS]

extern "C" rasm_rhino_status rasm_rhino_display_list_add(rasm_rhino_session* session, const rasm_rhino_display_list* list, rasm_rhino_display_callbacks callbacks, rasm_rhino_handle* handle) noexcept {
    return entry<&rasm_rhino_session::interactive, &interactive::State::scene>(
        session_key_of(session),
        values::borrowed(handle),
        [callbacks](interactive::scene::Scene& held, const rasm_rhino_display_list& spec) {
            return values::require_callbacks(callbacks).and_then([&held, &spec, callbacks] { return interactive::scene::add_list(held, spec, callbacks); });
        },
        values::borrowed(list));
}

extern "C" rasm_rhino_status rasm_rhino_display_list_define(rasm_rhino_session* session, rasm_rhino_handle handle, const rasm_rhino_display_list* list) noexcept {
    return entry<&rasm_rhino_session::interactive, &interactive::State::scene>(
        session_key_of(session),
        [handle](interactive::scene::Scene& held, const rasm_rhino_display_list& spec) { return interactive::scene::define_list(held, handle, spec); },
        values::borrowed(list));
}

extern "C" rasm_rhino_status rasm_rhino_display_list_refusal_read(rasm_rhino_session* session, const rasm_rhino_display_list* list, rasm_rhino_refused_row* refused) noexcept {
    return entry<&rasm_rhino_session::interactive, &interactive::State::scene>(session_key_of(session), values::borrowed(refused), interactive::scene::read_refusal, values::borrowed(list));
}

extern "C" rasm_rhino_status rasm_rhino_display_list_values_set(
    rasm_rhino_session* session, rasm_rhino_handle handle, uint32_t first, const double* _Nullable values, size_t count, rasm_rhino_transition transition) noexcept {
    const auto now = interactive::scene::Clock::now();
    return entry<&rasm_rhino_session::interactive, &interactive::State::scene>(session_key_of(session), [handle, first, values, count, transition, now](interactive::scene::Scene& held) {
        return values::elements_of(values, count).and_then([&](std::span<const double> taken) { return interactive::scene::set_list_values(held, handle, first, taken, transition, now); });
    });
}

extern "C" rasm_rhino_status rasm_rhino_display_list_bounds_read(rasm_rhino_session* session, rasm_rhino_handle handle, rasm_rhino_bounding_box* bounds) noexcept {
    return entry<&rasm_rhino_session::interactive, &interactive::State::scene>(
        session_key_of(session), values::borrowed(bounds), std::bind_back(interactive::scene::read_list_bounds, handle, interactive::scene::Clock::now()));
}

extern "C" rasm_rhino_status rasm_rhino_display_list_draw(rasm_rhino_session* session, rasm_rhino_handle handle, void* pipeline) noexcept {
    const auto now = interactive::scene::Clock::now();
    return entry<&rasm_rhino_session::interactive, &interactive::State::scene>(
        session_key_of(session),
        [handle, now](interactive::scene::Scene& held, CRhinoDisplayPipeline& target) { return interactive::scene::draw_list(held, handle, target, now); },
        values::borrowed(static_cast<CRhinoDisplayPipeline*>(pipeline)));
}

extern "C" rasm_rhino_status rasm_rhino_display_list_drag(rasm_rhino_session* session, rasm_rhino_handle handle, uint32_t document) noexcept {
    const auto now = interactive::scene::Clock::now();
    return entry<&rasm_rhino_session::interactive, &interactive::State::scene>(session_key_of(session), [handle, document, now](interactive::scene::Scene& held) {
        return values::build_from([&held, now](const std::shared_ptr<interactive::scene::List>& list, const CRhinoDoc& target) { return interactive::gestures::gizmo(held, list, target, now); },
            held.lists.find(handle),
            values::document_of(document));
    });
}

// --- [PICKS]

extern "C" rasm_rhino_status rasm_rhino_pick_filter_register(
    rasm_rhino_session* session, const rasm_rhino_pick_filter* filter, rasm_rhino_pick_filter_callbacks callbacks, rasm_rhino_handle* handle) noexcept {
    return entry<&rasm_rhino_session::interactive, &interactive::State::filters>(
        session_key_of(session), values::borrowed(handle), std::bind_back(&interactive::picks::Pick_filters::add, callbacks), values::borrowed(filter));
}

// --- [HOSTS]

extern "C" rasm_rhino_status rasm_rhino_host_add(rasm_rhino_session* session, rasm_rhino_handle list, const rasm_rhino_host* host, rasm_rhino_handle* handle) noexcept {
    const auto now = interactive::scene::Clock::now();
    return entry<&rasm_rhino_session::interactive>(
        session_key_of(session),
        values::borrowed(handle),
        [list, now](interactive::State& held, const rasm_rhino_host& described) { return interactive::hosts::add(held, list, described, now); },
        values::borrowed(host));
}

extern "C" rasm_rhino_status rasm_rhino_host_rebind(rasm_rhino_session* session, rasm_rhino_handle host, rasm_rhino_uuid from, rasm_rhino_uuid to) noexcept {
    return entry<&rasm_rhino_session::interactive>(session_key_of(session), std::bind_back(interactive::hosts::rebind, host, std::bit_cast<ON_UUID>(from), std::bit_cast<ON_UUID>(to)));
}

extern "C" rasm_rhino_status rasm_rhino_host_focus(rasm_rhino_session* session, uint32_t document) noexcept {
    return entry<&rasm_rhino_session::interactive>(session_key_of(session), std::bind_back(interactive::hosts::focus, document, interactive::scene::Clock::now()));
}

extern "C" rasm_rhino_status rasm_rhino_host_widgets_read(rasm_rhino_session* session, rasm_rhino_object object, rasm_rhino_rows handles) noexcept {
    return entry<&rasm_rhino_session::interactive>(session_key_of(session), [object, handles](interactive::State& held) {
        return values::object_of(object).transform([&](const CRhinoObject& found) { values::deliver(handles, interactive::hosts::widgets_of(held, found)); });
    });
}

}
