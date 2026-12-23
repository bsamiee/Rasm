#pragma once

#include <algorithm>
#include <atomic>
#include <concepts>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <type_traits>
#include <utility>

#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/callbacks.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"

namespace rhino::values {

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Callbacks>
concept Releasing = std::is_trivially_copyable_v<Callbacks> && requires(const Callbacks& callbacks) {
    { callbacks.released(callbacks.context) } -> std::same_as<void>;
    { callbacks.on != nullptr } -> std::same_as<bool>;
};

template <Releasing Callbacks>
class Registration {
public:
    explicit Registration(Callbacks callbacks)
        : guard_{std::make_shared<Guard>(callbacks)} {}

    auto adopt() noexcept -> void { guard_->adopted.store(true, std::memory_order::relaxed); }

    auto ask(const auto& event) const noexcept -> std::expected<void, Rhino_error> { return ask(&Callbacks::on, &event); }

    auto notify(const auto& event) const noexcept -> void {
        dispatch(&Callbacks::on, [](rhino_status) static noexcept {}, &event);
    }

    template <typename Call, typename... Args>
    auto ask(Call Callbacks::* member, Args&&... args) const noexcept -> std::expected<void, Rhino_error> {
        return dispatch(member, outcome_of, std::forward<Args>(args)...);
    }

private:
    struct Guard {
        Callbacks callbacks;
        std::atomic<bool> adopted{};

        explicit Guard(Callbacks held) noexcept
            : callbacks{held} {}

        Guard(Guard&&) = delete("only the final owner can release a callback");
        auto operator=(Guard&&) -> Guard& = delete("only the final owner can release a callback");

        ~Guard() noexcept {
            const auto release = adopted.load(std::memory_order::relaxed) && callbacks.released != nullptr ? std::optional{std::bind_front(callbacks.released, callbacks.context)} : std::nullopt;
            std::ranges::for_each(release, [](const auto& owed) static {
                const Protected_region region;
                contain(owed);
            });
        }
    };

    template <typename Call, typename... Args>
    auto dispatch(Call Callbacks::* member, auto finish, Args&&... args) const noexcept {
        const Protected_region region;
        const auto pin = guard_;
        const auto& callbacks = pin->callbacks;
        const auto call = callbacks.*member;
        return unpooled_catch(finish, [&] { return std::invoke(finish, call != nullptr ? call(callbacks.context, std::forward<Args>(args)...) : rhino_status_declined); });
    }

    std::shared_ptr<Guard> guard_;
};

template <Releasing Callbacks>
Registration(Callbacks) -> Registration<Callbacks>;

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto require_callbacks(const Releasing auto& callbacks) noexcept -> std::expected<void, Rhino_error> { return require(callbacks.on != nullptr, Rhino_error::invalid); }

}
