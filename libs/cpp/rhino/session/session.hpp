#pragma once

#include <bit>
#include <concepts>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <utility>

#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/handles.h"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/retirement.hpp"

namespace rhino::session {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Session_key : std::uintptr_t {};

}

// --- [SERVICES] ------------------------------------------------------------------------

namespace rhino::document {

struct State;

}

namespace rhino::events {

class State;

}

namespace rhino::render {

class State;

}

namespace rhino::viewport {

struct State;

}

namespace rhino::interactive {

struct State;

}

struct rasm_rhino_session : rhino::values::Protected_region::Retire_node {
    rasm_rhino_session() noexcept;
    ~rasm_rhino_session() noexcept;

    std::unique_ptr<rhino::document::State> document;
    std::unique_ptr<rhino::events::State> events;
    std::unique_ptr<rhino::render::State> render;
    std::shared_ptr<rhino::viewport::State> viewport;
    std::shared_ptr<rhino::interactive::State> interactive;
    std::uint32_t first_pool{};
};

namespace rhino::session {

// --- [OPERATIONS] ----------------------------------------------------------------------

inline constexpr auto session_key_of = [](const rasm_rhino_session* _Nullable session) static noexcept -> std::optional<Session_key> {
    return session == nullptr ? std::nullopt : std::optional{std::bit_cast<Session_key>(session)};
};

auto pin_session(std::optional<Session_key> session) -> std::expected<std::shared_ptr<rasm_rhino_session>, values::Rhino_error>;

template <typename Work>
auto with_session(std::optional<Session_key> session, Work&& work [[clang::lifetimebound]]) noexcept {
    return [session, &work](
               auto&... inputs) { return pin_session(session).and_then([&](const std::shared_ptr<rasm_rhino_session>& held) { return std::invoke(std::forward<Work>(work), *held, inputs...); }); };
}

template <typename... Lent, std::invocable<rasm_rhino_session&, Lent&...> Work>
auto entry(std::optional<Session_key> session, Work&& work, std::optional<Lent&>... lent) noexcept -> rasm_rhino_status {
    const values::Protected_region region;
    return values::boundary(with_session(session, std::forward<Work>(work)), lent...);
}

template <typename Out, typename... Lent, std::invocable<rasm_rhino_session&, Lent&...> Work>
auto entry(std::optional<Session_key> session, std::optional<Out&> out, Work&& work, std::optional<Lent&>... lent) noexcept -> rasm_rhino_status {
    const values::Protected_region region;
    return values::boundary(out, with_session(session, std::forward<Work>(work)), lent...);
}

}
