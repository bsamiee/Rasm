#pragma once

#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <type_traits>
#include <utility>
#include <vector>

#include "rhino/runtime/runtime.h"

namespace rasm::rhino {

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Callbacks>
concept Releasing = std::is_trivially_copyable_v<Callbacks> && requires(const Callbacks& callbacks) { callbacks.released(callbacks.context); };

template <typename Callbacks, typename Event>
concept Answering = Releasing<Callbacks> && requires(const Callbacks& callbacks, const Event& event) {
    { callbacks.on(callbacks.context, &event) } -> std::same_as<RasmRhinoStatus>;
};

template <typename Read, typename Owner, typename Event>
concept Reading = std::invocable<Read&, Owner&, RasmRhinoHandle> && requires(const std::invoke_result_t<Read&, Owner&, RasmRhinoHandle>& registration, const Event& event) {
    { registration->ask(event) } -> std::same_as<RasmRhinoStatus>;
};

// --- [ERRORS] --------------------------------------------------------------------------

enum class Refusal : std::uint8_t {
    Declined = RasmRhinoStatusDeclined,
    Missing = RasmRhinoStatusMissing,
    Invalid = RasmRhinoStatusInvalid,
    Outside = RasmRhinoStatusOutside,
    Mismatched = RasmRhinoStatusMismatched,
    Unsupported = RasmRhinoStatusUnsupported,
};

// --- [SERVICES] ------------------------------------------------------------------------

template <typename Value>
    requires std::is_nothrow_move_constructible_v<Value>
class Pool {
public:
    // --- [HANDLES]

    struct Entry {
        RasmRhinoHandle handle;
        std::reference_wrapper<const Value> value;
    };

    template <std::invocable<RasmRhinoHandle> Make>
        requires std::convertible_to<std::invoke_result_t<Make, RasmRhinoHandle>, std::expected<Value, Refusal>>
    auto add(Make make) -> std::expected<RasmRhinoHandle, Refusal> {
        const std::optional<std::uint32_t> index = reserve();
        if (!index) {
            return std::unexpected{Refusal::Outside};
        }
        const RasmRhinoHandle handle{.index = *index, .generation = slots_[*index].generation};
        const Reservation reservation{*this, *index};
        std::expected<Value, Refusal> made = std::invoke(std::move(make), handle);
        return std::move(made).transform([this, handle](Value&& value) noexcept {
            slots_[handle.index].value.emplace(std::move(value));
            return handle;
        });
    }

    auto find(this auto& self [[clang::lifetimebound]], RasmRhinoHandle handle) noexcept {
        using Found = std::remove_reference_t<decltype(*self.slots_[handle.index].value)>;
        return self.contains(handle) ? std::expected<std::reference_wrapper<Found>, Refusal>{*self.slots_[handle.index].value} : std::unexpected{Refusal::Missing};
    }

    auto contains(RasmRhinoHandle handle) const noexcept -> bool {
        return handle.index < slots_.size() && slots_[handle.index].generation == handle.generation && slots_[handle.index].value.has_value();
    }

    auto remove(RasmRhinoHandle handle) noexcept -> std::expected<void, Refusal> {
        if (!contains(handle)) {
            return std::unexpected{Refusal::Missing};
        }
        vacate(handle.index);
        return {};
    }

    auto release(RasmRhinoHandle handle) noexcept -> void {
        if (contains(handle)) {
            vacate(handle.index);
        }
    }

    auto entries() const noexcept [[clang::lifetimebound]] {
        return std::views::indices(slots_.size()) | std::views::filter([this](std::size_t index) { return slots_[index].value.has_value(); }) | std::views::transform([this](std::size_t index) {
                   return Entry{.handle = {.index = static_cast<std::uint32_t>(index), .generation = slots_[index].generation}, .value = *slots_[index].value};
               });
    }

private:
    // --- [SLOTS]

    struct Slot {
        std::optional<Value> value;
        std::uint32_t generation{1U};
        std::optional<std::uint32_t> next;
    };

    class Reservation {
    public:
        Reservation(Pool& pool, std::uint32_t index) noexcept
            : pool_{pool}, index_{index} {}

        Reservation(const Reservation&) = delete("a reservation returns its slot once");
        Reservation(Reservation&&) = delete("a reservation returns its slot once");
        auto operator=(const Reservation&) -> Reservation& = delete("a reservation returns its slot once");
        auto operator=(Reservation&&) -> Reservation& = delete("a reservation returns its slot once");

        ~Reservation() {
            if (!pool_.slots_[index_].value) {
                pool_.vacate(index_);
            }
        }

    private:
        Pool& pool_;
        std::uint32_t index_;
    };

    auto reserve() -> std::optional<std::uint32_t> {
        if (!free_ && std::in_range<std::uint32_t>(slots_.size())) {
            slots_.emplace_back();
            free_ = static_cast<std::uint32_t>(slots_.size() - 1);
        }
        if (!free_) {
            return std::nullopt;
        }
        const std::uint32_t index = *free_;
        free_ = slots_[index].next;
        return index;
    }

    auto vacate(std::uint32_t index) noexcept -> void {
        Slot& slot = slots_[index];
        std::optional<Value> taken = std::exchange(slot.value, std::nullopt);
        slot.generation += 1U;
        if (slot.generation != std::numeric_limits<std::uint32_t>::max()) {
            slot.next = std::exchange(free_, index);
        }
        taken.reset();
    }

    std::vector<Slot> slots_;
    std::optional<std::uint32_t> free_;
};

template <Releasing Callbacks>
class Registration {
public:
    explicit Registration(Callbacks callbacks)
        : held_{std::make_shared<Held>(callbacks)} {}

    template <typename Event>
        requires Answering<Callbacks, Event>
    auto ask(const Event& event) const -> RasmRhinoStatus {
        return held_->callbacks.on(held_->callbacks.context, &event);
    }

    template <typename Event>
        requires Answering<Callbacks, Event>
    auto notify(const Event& event) const -> void {
        held_->callbacks.on(held_->callbacks.context, &event);
    }

private:
    struct Held {
        explicit Held(Callbacks registered) noexcept
            : callbacks{registered} {}

        Held(const Held&) = delete("a held callback set releases its context once");
        Held(Held&&) = delete("a held callback set releases its context once");
        auto operator=(const Held&) -> Held& = delete("a held callback set releases its context once");
        auto operator=(Held&&) -> Held& = delete("a held callback set releases its context once");

        ~Held() { callbacks.released(callbacks.context); }

        Callbacks callbacks;
    };

    std::shared_ptr<const Held> held_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [STATUS]

constexpr auto status_of(const std::expected<void, Refusal>& result) noexcept -> RasmRhinoStatus { return result ? RasmRhinoStatusDone : static_cast<RasmRhinoStatus>(result.error()); }

template <typename Value>
    requires std::is_trivially_copyable_v<Value>
auto status_of(const std::expected<Value, Refusal>& result, Value& out) noexcept -> RasmRhinoStatus {
    return status_of(result.transform([&out](const Value& value) noexcept { out = value; }));
}

template <typename Owned, typename Out>
    requires std::assignable_from<Out&, Owned*>
auto status_of(std::expected<std::unique_ptr<Owned>, Refusal> result, Out& out) noexcept -> RasmRhinoStatus {
    return status_of(std::move(result).transform([&out](std::unique_ptr<Owned> owned) noexcept { out = owned.release(); }));
}

// --- [CALLBACKS]

template <typename Value, std::regular_invocable<const Value&> Projection>
auto registration_of(const Pool<Value>& pool, RasmRhinoHandle handle, Projection projection) {
    return pool.find(handle).transform([&projection](const Value& value) { return std::optional{std::invoke(projection, value)}; }).value_or(std::nullopt);
}

template <typename Owner, typename Read, typename Event>
    requires Reading<Read, Owner, Event>
auto ask(const std::weak_ptr<Owner>& owner, Read read, RasmRhinoHandle handle, const Event& event) -> RasmRhinoStatus {
    const std::shared_ptr<Owner> held = owner.lock();
    return (held == nullptr ? std::nullopt : std::invoke(read, *held, handle))
        .transform([&held, &read, handle, &event](const auto& registration) {
            const RasmRhinoStatus status = registration.ask(event);
            return std::invoke(read, *held, handle) ? status : RasmRhinoStatusMissing;
        })
        .value_or(RasmRhinoStatusMissing);
}

template <typename Owner, typename Read, typename Event>
    requires Reading<Read, Owner, Event>
auto notify(const std::weak_ptr<Owner>& owner, Read read, RasmRhinoHandle handle, const Event& event) -> void {
    const std::shared_ptr<Owner> held = owner.lock();
    if (const auto registration = held == nullptr ? std::nullopt : std::invoke(read, *held, handle)) {
        registration->notify(event);
    }
}

}
