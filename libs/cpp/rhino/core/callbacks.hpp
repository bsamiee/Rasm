#pragma once

#include <algorithm>
#include <concepts>
#include <expected>
#include <functional>
#include <memory>
#include <optional>
#include <type_traits>

#include "rhino/core/boundary.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/main_thread.hpp"
#include "rhino/core/runtime.h"
#include "rhino/core/status.hpp"

namespace rasm::rhino {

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

    auto adopt() noexcept -> void { guard_->release = guard_->callbacks.released; }

    template <typename Event>
        requires Answering<Callbacks, Event>
    auto ask(const Event& event) const -> std::expected<void, Refusal> {
        const Protected_region region;
        const std::shared_ptr<Guard> pin = guard_;
        return outcome_of(pin->callbacks.on(pin->callbacks.context, &event));
    }

    template <typename Event>
        requires Answering<Callbacks, Event>
    auto notify(const Event& event) const -> void {
        const Protected_region region;
        const std::shared_ptr<Guard> pin = guard_;
        pin->callbacks.on(pin->callbacks.context, &event);
    }

private:
    struct Guard {
        Callbacks callbacks;
        decltype(Callbacks::released) release{nullptr};

        explicit Guard(Callbacks held) noexcept
            : callbacks{held} {}

        Guard(const Guard&) = delete("guard owns callback release uniqueness");
        auto operator=(const Guard&) -> Guard& = delete("guard owns callback release uniqueness");
        Guard(Guard&&) = delete("guard owns callback release uniqueness");
        auto operator=(Guard&&) -> Guard& = delete("guard owns callback release uniqueness");

        ~Guard() noexcept {
            const auto pending = release == nullptr ? std::nullopt : std::optional{release};
            std::ranges::for_each(pending, [this](auto perform) { contain(std::bind_front(perform, callbacks.context)); });
        }
    };

    std::shared_ptr<Guard> guard_;
};

template <Releasing Callbacks>
Registration(Callbacks) -> Registration<Callbacks>;

// --- [OPERATIONS] ----------------------------------------------------------------------

template <Releasing Callbacks>
    requires requires(const Callbacks& callbacks) { callbacks.on != nullptr; }
constexpr auto require_callbacks(const Callbacks& callbacks) noexcept -> std::expected<void, Refusal> {
    return require(callbacks.on != nullptr, Refusal::invalid);
}

}
