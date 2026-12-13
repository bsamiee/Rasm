#pragma once

#include <bit>
#include <concepts>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <utility>

#include "rhino/core/boundary.hpp"
#include "rhino/core/main_thread.hpp"
#include "rhino/core/runtime.h"
#include "rhino/core/status.hpp"

// --- [SERVICES] ------------------------------------------------------------------------

namespace rasm::rhino::scene {

struct State;

}

namespace rasm::rhino::events {

class State;

}

namespace rasm::rhino::grips {

class State;

}

namespace rasm::rhino::document {

struct State;

}

namespace rasm::rhino::render {

class State;

}

namespace rasm::rhino::viewport {

struct State;

}

namespace rasm::rhino::ui {

struct State;

}

namespace rasm::rhino::widgets {

class State;

}

struct rasm_rhino_session : rasm::rhino::Protected_region::Retire_node {
    rasm_rhino_session() noexcept;
    ~rasm_rhino_session() noexcept;

    std::shared_ptr<rasm::rhino::widgets::State> widgets;
    std::shared_ptr<rasm::rhino::grips::State> grips;
    std::unique_ptr<rasm::rhino::document::State> document;
    std::shared_ptr<rasm::rhino::ui::State> ui;
    std::unique_ptr<rasm::rhino::events::State> events;
    std::unique_ptr<rasm::rhino::render::State> render;
    std::shared_ptr<rasm::rhino::viewport::State> viewport;
    std::shared_ptr<rasm::rhino::scene::State> scene;
    std::uint32_t first_pool{};
};

namespace rasm::rhino {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Session_key : std::uintptr_t {};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline constexpr auto session_key_of = [](const rasm_rhino_session* _Nullable session) static noexcept -> std::optional<Session_key> {
    return session == nullptr ? std::nullopt : std::optional{std::bit_cast<Session_key>(session)};
};

auto pin_session(std::optional<Session_key> session) -> std::expected<std::shared_ptr<rasm_rhino_session>, Refusal>;

template <typename Work>
auto with_session(const rasm_rhino_session* _Nullable session, Work&& work [[clang::lifetimebound]]) noexcept {
    return [key = session_key_of(session), &work](
               auto&... inputs) { return pin_session(key).and_then([&](const std::shared_ptr<rasm_rhino_session>& held) { return std::invoke(std::forward<Work>(work), *held, inputs...); }); };
}

template <typename... Lent, std::invocable<rasm_rhino_session&, Lent&...> Work>
auto entry(const rasm_rhino_session* _Nullable session, Work&& work, std::optional<Lent&>... lent) noexcept -> rasm_rhino_status {
    const Protected_region region;
    return boundary(with_session(session, std::forward<Work>(work)), lent...);
}

template <typename Out, typename... Lent, std::invocable<rasm_rhino_session&, Lent&...> Work>
auto entry(const rasm_rhino_session* _Nullable session, std::optional<Out&> out, Work&& work, std::optional<Lent&>... lent) noexcept -> rasm_rhino_status {
    const Protected_region region;
    return boundary(out, with_session(session, std::forward<Work>(work)), lent...);
}

}
