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
        return reserve().and_then([this, &make](std::uint32_t index) {
            const RasmRhinoHandle handle = handle_at(index);
            return std::expected<Value, Refusal>{std::invoke(std::move(make), handle)}
                .transform([this, handle](Value&& value) noexcept {
                    slots_[handle.index].value.emplace(std::move(value));
                    return handle;
                })
                .transform_error([this, handle](Refusal refusal) noexcept {
                    vacate(handle.index);
                    return refusal;
                });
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
        return find(handle).transform([this, handle](Value& found) noexcept {
            Value taken = std::move(found);
            vacate(handle.index);
            return taken;
        });
    }

    auto remove(RasmRhinoHandle handle) noexcept -> std::expected<void, Refusal> {
        return take(handle).transform([](const Value&) noexcept {});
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

    auto handle_at(std::uint32_t index) const noexcept -> RasmRhinoHandle { return {.index = index, .generation = slots_[index].generation, .pool = serial_}; }

    auto reserve() -> std::expected<std::uint32_t, Refusal> {
        if (!vacant_.empty()) {
            const std::uint32_t index = vacant_.back();
            vacant_.pop_back();
            return index;
        }
        if (!std::in_range<std::uint32_t>(slots_.size())) {
            return std::unexpected{Refusal::OutOfRange};
        }
        slots_.emplace_back();
        return static_cast<std::uint32_t>(slots_.size() - 1);
    }

    auto vacate(std::uint32_t index) noexcept -> void {
        Slot& slot = slots_[index];
        slot.value.reset();
        slot.generation += 1U;
        if (slot.generation != std::numeric_limits<std::uint32_t>::max()) {
            vacant_.push_back(index);
        }
    }

    std::uint32_t serial_;
    std::vector<Slot> slots_;
    std::vector<std::uint32_t> vacant_;
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto operator==(RasmRhinoHandle left, RasmRhinoHandle right) noexcept -> bool { return left.index == right.index && left.generation == right.generation && left.pool == right.pool; }
