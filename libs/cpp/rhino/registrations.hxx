#pragma once

#include <algorithm>
#include <atomic>
#include <concepts>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <mutex>
#include <optional>
#include <stop_token>
#include <type_traits>
#include <unordered_map>
#include <utility>

#include <boost/scope/scope_exit.hpp>

#include "data/outcomes/requirements.hxx"

#include "boundary.hxx"
#include "errors.h"
#include "errors.hxx"
#include "threads.hxx"

namespace rhino::values {

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Callbacks>
concept Callback_table = std::is_trivially_copyable_v<Callbacks> && requires(const Callbacks& callbacks) {
    { callbacks.released(callbacks.context) } -> std::same_as<void>;
    { callbacks.on != nullptr } -> std::same_as<bool>;
};

template <Callback_table Callbacks>
class Registration {
public:
    explicit Registration(Callbacks callbacks, std::stop_token closing = {})
        : state_{std::make_shared<State>(callbacks, std::move(closing))} {}

    auto adopt() noexcept -> void { state_->ownership.store(Ownership::adopted, std::memory_order::release); }

    auto retire() noexcept -> void {
        auto owned = Ownership::adopted;
        state_->ownership.compare_exchange_strong(owned, Ownership::retired, std::memory_order::release);
    }

    auto active() const noexcept -> bool { return state_->active(); }

    auto has_handler() const noexcept -> bool { return state_->callbacks.on != nullptr; }

    auto registered() const noexcept -> bool { return state_->ownership.load(std::memory_order_acquire) == Ownership::adopted && !state_->closing.stop_requested(); }

    auto ask(const auto& event) const noexcept -> std::expected<void, Rhino_error> { return ask(&Callbacks::on, &event); }

    auto notify(const auto& event) const noexcept -> void { notify(&Callbacks::on, &event); }

    template <typename Call, typename... Args>
    auto ask(Call Callbacks::* member, Args&&... args) const noexcept -> std::expected<void, Rhino_error> {
        return dispatch(member, outcome_of, std::forward<Args>(args)...);
    }

    template <typename Call, typename... Args>
    auto notify(Call Callbacks::* member, Args&&... args) const noexcept -> void {
        dispatch(member, [](rhino_status) static noexcept {}, std::forward<Args>(args)...);
    }

private:
    enum class Ownership : std::uint8_t { borrowed, adopted, retired };

    struct State {
        Callbacks callbacks;
        std::stop_token closing;
        std::atomic<Ownership> ownership{Ownership::borrowed};

        State(Callbacks registered_callbacks, std::stop_token session) noexcept
            : callbacks{registered_callbacks}, closing{std::move(session)} {}

        auto active() const noexcept -> bool { return !closing.stop_requested() && ownership.load(std::memory_order::acquire) != Ownership::retired; }

        State(State&&) = delete("only the final owner can release a callback");
        auto operator=(State&&) -> State& = delete("only the final owner can release a callback");

        ~State() noexcept {
            const bool owned = ownership.load(std::memory_order::acquire) != Ownership::borrowed && callbacks.released != nullptr;
            const auto release_callback = owned ? std::optional{std::bind_front(callbacks.released, callbacks.context)} : std::nullopt;
            std::ranges::for_each(release_callback, [](const auto& release) static {
                const Protected_region region;
                contain(release);
            });
        }
    };

    template <typename Call, typename... Args>
    auto dispatch(Call Callbacks::* member, auto finish, Args&&... args) const noexcept {
        const Protected_region region;
        const auto state = state_;
        const auto& callbacks = state->callbacks;
        const auto call = callbacks.*member;
        return unpooled_catch(finish, [&] {
            const auto status = call != nullptr && state->active() ? call(callbacks.context, std::forward<Args>(args)...) : rhino_status_declined;
            return std::invoke(finish, state->active() ? status : rhino_status_missing);
        });
    }

    std::shared_ptr<State> state_;
};

template <Callback_table Callbacks>
Registration(Callbacks, std::stop_token = {}) -> Registration<Callbacks>;

struct Live_registration : Protected_region::Retire_node {
    template <std::derived_from<Live_registration> Entry>
    static auto adopt(std::shared_ptr<Entry> registration) noexcept -> std::expected<std::shared_ptr<Entry>, Rhino_error> {
        return data::outcomes::require(registration->callbacks.active(), Rhino_error::missing).transform([&registration] noexcept {
            registration->callbacks.adopt();
            return std::move(registration);
        });
    }

    auto active(this const auto& self) noexcept -> bool { return self.callbacks.registered(); }

    static constexpr auto retire = []<std::derived_from<Live_registration> Entry>(std::shared_ptr<Entry> registration) static noexcept {
        registration->callbacks.retire();
        Protected_region::retire(std::move(registration));
    };
};

struct Lease {
    std::shared_ptr<const void> held;
    std::function<std::expected<void, Rhino_error>()> restore{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Value>
auto process_slot(const ON_UUID& id) -> Value& {
    struct Registry {
        Unfair_lock gate{};
        std::unordered_map<ON_UUID, Value, ON_UuidHasher> slots{};
    };

    [[clang::no_destroy]] static Registry registry;
    const std::scoped_lock lock{registry.gate};
    return registry.slots[id];
}

template <typename End>
    requires std::invocable<const End&> && std::is_nothrow_move_constructible_v<End>
auto held_until(End end) -> std::shared_ptr<const void> {
    auto finish = boost::scope::make_scope_exit([release = std::move(end)] noexcept { contain(release); });
    return std::make_shared<decltype(finish)>(std::move(finish));
}

template <typename Value, std::invocable Make>
auto shared_while_held(std::weak_ptr<Value>& current, Make make) -> std::shared_ptr<Value> {
    const auto publish = [&current](std::shared_ptr<Value> owned) {
        current = owned;
        return owned;
    };
    auto held = current.lock();
    return held ? std::move(held) : publish(std::invoke(make));
}

constexpr auto require_callbacks(const Callback_table auto& callbacks) noexcept -> std::expected<void, Rhino_error> { return data::outcomes::require(callbacks.on != nullptr, Rhino_error::invalid); }

}
