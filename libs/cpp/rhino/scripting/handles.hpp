#pragma once

#include <rasm/rhino/scripting.h>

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

namespace rasm::rhino {

// --- [ERRORS] --------------------------------------------------------------------------

enum class Refusal : std::underlying_type_t<RasmRhinoStatus> {
    Declined = RasmRhinoStatusDeclined,
    Missing = RasmRhinoStatusMissing,
    Invalid = RasmRhinoStatusInvalid,
    Outside = RasmRhinoStatusOutside,
    Mismatched = RasmRhinoStatusMismatched,
    Unsupported = RasmRhinoStatusUnsupported,
};

// --- [SERVICES] ------------------------------------------------------------------------

template <std::move_constructible Value>
class Pool {
public:
    struct Entry {
        RasmRhinoHandle handle;
        std::reference_wrapper<const Value> value;
    };

    template <std::invocable<RasmRhinoHandle> Make>
        requires std::same_as<std::invoke_result_t<Make, RasmRhinoHandle>, Value>
    auto add(Make make) -> std::expected<RasmRhinoHandle, Refusal> {
        if (!free_.empty()) {
            const RasmRhinoHandle handle{.index = free_.back(), .generation = generations_[free_.back()]};
            free_.pop_back();
            values_[handle.index].emplace(std::invoke(std::move(make), handle));
            return handle;
        }
        if (!std::in_range<std::uint32_t>(values_.size())) {
            return std::unexpected{Refusal::Outside};
        }
        const RasmRhinoHandle handle{.index = static_cast<std::uint32_t>(values_.size()), .generation = 1U};
        values_.emplace_back(std::invoke(std::move(make), handle));
        generations_.push_back(handle.generation);
        return handle;
    }

    auto find(RasmRhinoHandle handle) noexcept [[clang::lifetimebound]] -> std::expected<std::reference_wrapper<Value>, Refusal> {
        return handle.index < values_.size() && generations_[handle.index] == handle.generation && values_[handle.index] ? std::expected<std::reference_wrapper<Value>, Refusal>{*values_[handle.index]}
                                                                                                                         : std::unexpected{Refusal::Missing};
    }

    auto remove(RasmRhinoHandle handle) -> std::expected<void, Refusal> {
        return find(handle).transform([this, handle](Value&) { vacate(handle.index); });
    }

    auto release(RasmRhinoHandle handle) noexcept -> void {
        if (find(handle)) {
            vacate(handle.index);
        }
    }

    auto entries() const noexcept [[clang::lifetimebound]] {
        return std::views::indices(values_.size()) | std::views::filter([this](std::size_t index) { return values_[index].has_value(); }) | std::views::transform([this](std::size_t index) {
                   return Entry{.handle = {.index = static_cast<std::uint32_t>(index), .generation = generations_[index]}, .value = *values_[index]};
               });
    }

private:
    auto vacate(std::uint32_t index) -> void {
        std::optional<Value> taken = std::exchange(values_[index], std::nullopt);
        generations_[index] += 1U;
        if (generations_[index] != std::numeric_limits<std::uint32_t>::max()) {
            free_.push_back(index);
        }
        taken.reset();
    }

    std::vector<std::optional<Value>> values_;
    std::vector<std::uint32_t> generations_;
    std::vector<std::uint32_t> free_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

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

}
