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
        rasm_rhino_handle handle;
        std::reference_wrapper<const Value> value;
    };

    template <std::invocable<rasm_rhino_handle> Make>
        requires std::convertible_to<std::invoke_result_t<Make, rasm_rhino_handle>, std::expected<Value, Refusal>>
    auto add(Make make) -> std::expected<rasm_rhino_handle, Refusal> {
        return reserve().and_then([this, &make](rasm_rhino_handle handle) {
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

    auto find(this auto& self [[clang::lifetimebound]], rasm_rhino_handle handle) noexcept {
        using Found = std::expected<std::reference_wrapper<std::remove_reference_t<decltype(*self.slots_[handle.index].value)>>, Refusal>;
        if (handle.pool != self.serial_) {
            return Found{std::unexpected{Refusal::mismatched}};
        }
        if (handle.index >= self.slots_.size()) {
            return Found{std::unexpected{Refusal::missing}};
        }
        auto& slot = self.slots_[handle.index];
        return slot.generation == handle.generation && slot.value ? Found{*slot.value} : Found{std::unexpected{Refusal::missing}};
    }

    auto take(rasm_rhino_handle handle) noexcept -> std::expected<Value, Refusal> {
        return find(handle).transform([this, handle](Value& held) noexcept -> Value {
            Value taken = std::move(held);
            vacate(handle.index);
            return taken;
        });
    }

    auto remove(rasm_rhino_handle handle) noexcept -> std::expected<void, Refusal> {
        return take(handle).transform([](const Value&) noexcept {});
    }

    auto entries() const noexcept [[clang::lifetimebound]] {
        return std::views::indices(slots_.size())
               | std::views::filter([this](std::size_t index) { return slots_[index].value.has_value(); })
               | std::views::transform([this](std::size_t index) { return Entry{.handle = handle_at(static_cast<std::uint32_t>(index)), .value = *slots_[index].value}; });
    }

private:
    // --- [SLOTS]

    struct Slot {
        std::optional<Value> value;
        std::uint32_t generation{1U};
        std::optional<std::uint32_t> next;
    };

    auto handle_at(std::uint32_t index) const noexcept -> rasm_rhino_handle { return {.index = index, .generation = slots_[index].generation, .pool = serial_}; }

    auto reserve() -> std::expected<rasm_rhino_handle, Refusal> {
        if (!free_ && std::in_range<std::uint32_t>(slots_.size())) {
            slots_.emplace_back();
            free_ = static_cast<std::uint32_t>(slots_.size() - 1);
        }
        const std::optional<std::uint32_t> index = std::exchange(free_, free_ ? slots_[*free_].next : std::nullopt);
        return index ? std::expected<rasm_rhino_handle, Refusal>{handle_at(*index)} : std::unexpected{Refusal::out_of_range};
    }

    auto vacate(std::uint32_t index) noexcept -> void {
        slots_[index].generation += 1U;
        slots_[index].value.reset();
        if (slots_[index].generation != std::numeric_limits<std::uint32_t>::max()) {
            slots_[index].next = std::exchange(free_, index);
        }
    }

    std::uint32_t serial_;
    std::vector<Slot> slots_;
    std::optional<std::uint32_t> free_;
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto operator==(rasm_rhino_handle left, rasm_rhino_handle right) noexcept -> bool { return left.index == right.index && left.generation == right.generation && left.pool == right.pool; }
