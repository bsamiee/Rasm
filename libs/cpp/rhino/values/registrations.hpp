#pragma once

#include <algorithm>
#include <concepts>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <type_traits>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/retirement.hpp"

namespace rhino::values {

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Callbacks>
concept Releasing = std::is_trivially_copyable_v<Callbacks> && requires(const Callbacks& callbacks) {
    { callbacks.released(callbacks.context) } -> std::same_as<void>;
};

template <typename Callbacks, typename Event>
concept Answering = Releasing<Callbacks> && requires(const Callbacks& callbacks, const Event& event) {
    { callbacks.on(callbacks.context, &event) } -> std::same_as<rasm_rhino_status>;
};

// --- [SERVICES] ------------------------------------------------------------------------

template <Releasing Callbacks>
class Registration {
public:
    explicit Registration(Callbacks callbacks)
        : guard_{std::make_shared<Guard>(callbacks)} {}

    auto adopt() noexcept -> void {
        const auto call = guard_->callbacks.released;
        guard_->release = call == nullptr ? std::nullopt : std::optional{call};
    }

    template <typename Event>
        requires Answering<Callbacks, Event>
    auto ask(const Event& event) const -> std::expected<void, Rhino_error> {
        const Protected_region region;
        const std::shared_ptr<Guard> pin = guard_;
        return outcome_of(pin->callbacks.on(pin->callbacks.context, &event));
    }

    template <typename Event>
        requires Answering<Callbacks, Event>
    auto notify(const Event& event) const -> void {
        static_cast<void>(ask(event));
    }

private:
    struct Guard {
        Callbacks callbacks;
        std::optional<decltype(Callbacks::released)> release;

        explicit Guard(Callbacks held) noexcept
            : callbacks{held} {}

        Guard(const Guard&) = delete("guard owns callback release uniqueness");
        auto operator=(const Guard&) -> Guard& = delete("guard owns callback release uniqueness");
        Guard(Guard&&) = delete("guard owns callback release uniqueness");
        auto operator=(Guard&&) -> Guard& = delete("guard owns callback release uniqueness");

        ~Guard() noexcept {
            std::ranges::for_each(release, [this](auto call) { contain(std::bind_front(call, callbacks.context)); });
        }
    };

    std::shared_ptr<Guard> guard_;
};

template <Releasing Callbacks>
Registration(Callbacks) -> Registration<Callbacks>;

// --- [OPERATIONS] ----------------------------------------------------------------------

template <Releasing Callbacks>
    requires requires(const Callbacks& callbacks) { callbacks.on != nullptr; }
constexpr auto require_callbacks(const Callbacks& callbacks) noexcept -> std::expected<void, Rhino_error> {
    return require(callbacks.on != nullptr, Rhino_error::invalid);
}

}
