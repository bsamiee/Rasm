#include <rhinoSdkPlugInDeclare.h>

#include <algorithm>
#include <array>
#include <bit>
#include <concepts>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <memory>
#include <numeric>
#include <optional>
#include <tuple>
#include <type_traits>
#include <utility>
#include <vector>

#include "rhino/core/boundary.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/interop.hpp"
#include "rhino/core/main_thread.hpp"
#include "rhino/core/runtime.h"
#include "rhino/core/status.hpp"
#include "rhino/document/state.hpp"
#include "rhino/events/state.hpp"
#include "rhino/interactive/hosts/grips/state.hpp"
#include "rhino/interactive/hosts/overlay/overlay.hpp"
#include "rhino/interactive/hosts/widget/state.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/render/state.hpp"
#include "rhino/session/session.hpp"
#include "rhino/viewport/state.hpp"

// --- [SERVICES] ------------------------------------------------------------------------

rasm_rhino_session::rasm_rhino_session() noexcept = default;
rasm_rhino_session::~rasm_rhino_session() noexcept = default;

namespace rasm::rhino {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

template <auto Member, auto Release>
struct Pool_group {
    std::uint32_t count;

    template <auto Other>
    static constexpr bool owns = std::same_as<std::integral_constant<decltype(Member), Member>, std::integral_constant<decltype(Other), Other>>;

    static auto release(rasm_rhino_session& session, rasm_rhino_handle handle) -> std::expected<void, Refusal> { return std::invoke(Release, *(session.*Member), handle); }
};

// --- [SERVICES] ------------------------------------------------------------------------

struct Sessions {
    Unfair_lock gate;
    std::vector<std::shared_ptr<rasm_rhino_session>> live{};
    std::uint64_t next_pool{1U};

    auto find(Session_key key) noexcept {
        return std::ranges::find(live, std::optional{key}, [](const auto& session) static { return session_key_of(session.get()); });
    }

    [[clang::no_destroy]] static constinit Sessions open;
};

constinit Sessions Sessions::open{};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto pool_groups = std::tuple{
    Pool_group<&rasm_rhino_session::document, &document::State::release>{document::State::pool_count},
    Pool_group<&rasm_rhino_session::events, &events::State::release>{1U},
    Pool_group<&rasm_rhino_session::viewport, [](viewport::State& owner, rasm_rhino_handle handle) static { return owner.images.remove(handle); }>{1U},
    Pool_group<&rasm_rhino_session::scene, &scene::release>{2U},
    Pool_group<&rasm_rhino_session::render, &render::State::release>{render::State::pool_count},
};

constexpr auto pool_ends = std::apply(
    [](auto... group) static {
        const std::array counts{group.count...};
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

auto allocate_pool_block() -> std::expected<std::uint32_t, Refusal> {
    return Sessions::open.gate.run([] {
        const auto next = Sessions::open.next_pool + pool_ends.back();
        return require(std::in_range<std::uint32_t>(next - 1U), Refusal::out_of_range).transform([next] { return static_cast<std::uint32_t>(std::exchange(Sessions::open.next_pool, next)); });
    });
}

auto publish_session(const ON_UUID& product, std::uint32_t first_pool) -> std::reference_wrapper<rasm_rhino_session> {
    const auto owner = std::make_shared<rasm_rhino_session>();
    const auto scene_first = first_pool + pool_offset<&rasm_rhino_session::scene>();
    owner->first_pool = first_pool;
    owner->document = std::make_unique<document::State>(first_pool + pool_offset<&rasm_rhino_session::document>());
    owner->ui = std::make_unique<ui::State>();
    owner->events = std::make_unique<events::State>(product, first_pool + pool_offset<&rasm_rhino_session::events>());
    owner->render = std::make_unique<render::State>(first_pool + pool_offset<&rasm_rhino_session::render>());
    owner->viewport = std::make_shared<viewport::State>(first_pool + pool_offset<&rasm_rhino_session::viewport>());
    owner->scene = std::make_shared<scene::State>(owner->viewport, scene_first, scene_first + 1U);
    owner->widgets = std::make_shared<widgets::State>(product);
    owner->grips = std::make_shared<grips::State>(product);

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

auto release_handle(rasm_rhino_session& session, rasm_rhino_handle handle) -> std::expected<void, Refusal> {
    const auto offset = handle.pool - session.first_pool;
    return require(offset < pool_ends.back(), Refusal::mismatched).and_then([&session, handle, offset] {
        const auto group = std::ranges::distance(pool_ends.begin(), std::ranges::upper_bound(pool_ends, offset));
        return release_group[static_cast<std::size_t>(group)](session, handle);
    });
}

}

auto pin_session(std::optional<Session_key> session) -> std::expected<std::shared_ptr<rasm_rhino_session>, Refusal> {
    return require(session.has_value(), Refusal::invalid).and_then([session] {
        return Sessions::open.gate.run([key = *session] {
            const auto found = Sessions::open.find(key);
            return require(found != Sessions::open.live.end(), Refusal::missing).and_then([] { return require(on_rhino_main_thread(), Refusal::declined); }).transform([&found] { return *found; });
        });
    });
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_open(uint64_t interface_digest, rasm_rhino_uuid product, rasm_rhino_session* _Nullable* _Nonnull session) noexcept {
    return boundary(borrowed(session), [interface_digest, id = std::bit_cast<ON_UUID>(product)] {
        return require(on_rhino_main_thread(), Refusal::declined)
            .and_then([interface_digest] {
                return require(
                    interface_digest == RASM_RHINO_INTERFACE_DIGEST && RhinoSdkVersion() == RHINO_SDK_VERSION && RhinoSdkServiceRelease() >= RHINO_SDK_SERVICE_RELEASE, Refusal::unsupported);
            })
            .and_then([&id] { return require(!ON_UuidIsNil(id), Refusal::invalid); })
            .and_then(Protected_region::prepare)
            .and_then(allocate_pool_block)
            .transform([&id](std::uint32_t first_pool) { return publish_session(id, first_pool); });
    });
}

extern "C" void rasm_rhino_close(rasm_rhino_session* _Nullable session) noexcept {
    contain([session] {
        auto closing = session_key_of(session).transform(withdraw_session).value_or(nullptr);
        std::ranges::for_each(borrowed(closing.get()), [](rasm_rhino_session& held) {
            held.document->close();
            held.events->close();
        });
        Protected_region::end(std::move(closing));
    });
}

extern "C" rasm_rhino_status rasm_rhino_release(rasm_rhino_session* session, rasm_rhino_handle handle) noexcept {
    // rasm_rhino_release skips entry's region so an ordinary main-thread release finishes synchronously
    return boundary(with_session(session_key_of(session), std::bind_back(release_handle, handle)));
}

}
