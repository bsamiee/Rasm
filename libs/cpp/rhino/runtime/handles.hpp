#pragma once

#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
#include <optional>
#include <ranges>
#include <type_traits>
#include <utility>
#include <vector>

#include "rhino/runtime/runtime.h"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino {

// --- [SERVICES] ------------------------------------------------------------------------

template <typename Value>
    requires std::is_nothrow_move_constructible_v<Value>
class Pool {
public:
    explicit Pool(std::uint32_t serial) noexcept
        : serial_{serial} {}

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
        const RasmRhinoHandle handle = handle_at(*index);
        const Reservation reservation{*this, *index};
        std::expected<Value, Refusal> made = std::invoke(std::move(make), handle);
        return std::move(made).transform([this, handle](Value&& value) noexcept {
            slots_[handle.index].value.emplace(std::move(value));
            return handle;
        });
    }

    auto find(this auto& self [[clang::lifetimebound]], RasmRhinoHandle handle) noexcept {
        using Found = std::expected<std::reference_wrapper<std::remove_reference_t<decltype(*self.slots_[handle.index].value)>>, Refusal>;
        if (handle.pool != self.serial_) {
            return Found{std::unexpected{Refusal::Mismatched}};
        }
        if (handle.index >= self.slots_.size()) {
            return Found{std::unexpected{Refusal::Missing}};
        }
        auto& slot = self.slots_[handle.index];
        return slot.generation == handle.generation && slot.value ? Found{*slot.value} : Found{std::unexpected{Refusal::Missing}};
    }

    auto take(RasmRhinoHandle handle) noexcept -> std::expected<Value, Refusal> {
        return find(handle).transform([this, handle](const Value&) noexcept { return *vacate(handle.index); });
    }

    auto remove(RasmRhinoHandle handle) noexcept -> std::expected<void, Refusal> {
        return take(handle).transform([](Value&&) noexcept {});
    }

    auto entries() const noexcept [[clang::lifetimebound]] {
        return std::views::indices(slots_.size()) | std::views::filter([this](std::size_t index) { return slots_[index].value.has_value(); })
               | std::views::transform([this](std::size_t index) { return Entry{.handle = handle_at(static_cast<std::uint32_t>(index)), .value = *slots_[index].value}; });
    }

private:
    // --- [SLOTS]

    struct Slot {
        std::optional<Value> value;
        std::uint32_t generation{1U};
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

    auto handle_at(std::uint32_t index) const noexcept -> RasmRhinoHandle { return {.index = index, .generation = slots_[index].generation, .pool = serial_}; }

    auto reserve() -> std::optional<std::uint32_t> {
        if (!vacant_.empty()) {
            const std::uint32_t index = vacant_.back();
            vacant_.pop_back();
            return index;
        }
        if (!std::in_range<std::uint32_t>(slots_.size())) {
            return std::nullopt;
        }
        slots_.emplace_back();
        return static_cast<std::uint32_t>(slots_.size() - 1);
    }

    auto vacate(std::uint32_t index) noexcept -> std::optional<Value> {
        Slot& slot = slots_[index];
        std::optional<Value> taken = std::exchange(slot.value, std::nullopt);
        slot.generation += 1U;
        if (slot.generation != std::numeric_limits<std::uint32_t>::max()) {
            vacant_.push_back(index);
        }
        return taken;
    }

    std::uint32_t serial_;
    std::vector<Slot> slots_;
    std::vector<std::uint32_t> vacant_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto same(RasmRhinoHandle left, RasmRhinoHandle right) noexcept -> bool { return left.index == right.index && left.generation == right.generation && left.pool == right.pool; }

}
