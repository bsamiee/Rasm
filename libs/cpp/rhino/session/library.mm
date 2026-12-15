#include "rhino/session/library.h"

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
#include <tuple>
#include <type_traits>
#include <utility>
#include <vector>

#include "rhino/document/state.hpp"
#include "rhino/events/watchers.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/render/state.hpp"
#include "rhino/session/session.hpp"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/handles.h"
#include "rhino/values/objects.h"
#include "rhino/values/objects.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/retirement.hpp"
#include "rhino/viewport/state.hpp"

namespace rhino::session {

namespace {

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

}

auto pin_session(std::optional<Session_key> session) -> std::expected<std::shared_ptr<rasm_rhino_session>, values::Rhino_error> {
    return values::require(session.has_value(), values::Rhino_error::invalid).and_then([session] {
        return Sessions::open.gate.run([key = *session] {
            const auto found = Sessions::open.find(key);
            return values::require(found != Sessions::open.live.end(), values::Rhino_error::missing)
                .and_then([] { return values::require(values::on_main_thread(), values::Rhino_error::declined); })
                .transform([&found] { return *found; });
        });
    });
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_interface_verify(uint64_t digest) noexcept {
    return values::status_of(values::require(digest == RASM_RHINO_INTERFACE_DIGEST, values::Rhino_error::unsupported));
}

extern "C" rasm_rhino_status rasm_rhino_open(rasm_rhino_uuid product, rasm_rhino_session* _Nullable* _Nonnull session) noexcept {
    return values::boundary(values::borrowed(session), [id = std::bit_cast<ON_UUID>(product)] {
        return values::require(values::on_main_thread(), values::Rhino_error::declined)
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

}
