#pragma once

#include <algorithm>
#include <concepts>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <type_traits>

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

// --- [SERVICES] ------------------------------------------------------------------------

template <Releasing Callbacks>
class Registration {
public:
    explicit Registration(Callbacks callbacks)
        : guard_{std::make_shared<Guard>(callbacks)} {}

    auto adopt() noexcept -> void { guard_->adopted = guard_->callbacks.released != nullptr; }

    auto ask(const auto& event) const noexcept -> std::expected<void, Rhino_error> { return dispatch(event, outcome_of); }

    auto notify(const auto& event) const noexcept -> void {
        dispatch(event, [](rhino_status) static noexcept {});
    }

private:
    struct Guard {
        explicit Guard(Callbacks held) noexcept
            : callbacks{held} {}

        Guard(Guard&&) = delete("only the final owner can release a callback");
        auto operator=(Guard&&) -> Guard& = delete("only the final owner can release a callback");

        ~Guard() noexcept {
            const auto release = adopted ? std::optional{std::bind_front(callbacks.released, callbacks.context)} : std::nullopt;
            std::ranges::for_each(release, [](const auto& call) static noexcept {
                const Protected_region region;
                contain(call);
            });
        }

        Callbacks callbacks;
        bool adopted{};
    };

    auto dispatch(const auto& event, auto finish) const noexcept {
        const Protected_region region;
        return unpooled_catch(finish, [pin = guard_, &event, finish] { return std::invoke(finish, pin->callbacks.on(pin->callbacks.context, &event)); });
    }

    std::shared_ptr<Guard> guard_;
};

template <Releasing Callbacks>
Registration(Callbacks) -> Registration<Callbacks>;

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto require_callbacks(const Releasing auto& callbacks) noexcept -> std::expected<void, Rhino_error> { return require(callbacks.on != nullptr, Rhino_error::invalid); }

}
