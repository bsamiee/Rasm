#pragma once

#include <algorithm>
#include <concepts>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <ranges>
#include <type_traits>
#include <utility>

#include "rhino/core/runtime.h"

namespace rasm::rhino {

// --- [ERRORS] --------------------------------------------------------------------------

enum class Refusal : std::uint8_t {
    declined = rasm_rhino_status_declined,
    missing = rasm_rhino_status_missing,
    invalid = rasm_rhino_status_invalid,
    out_of_range = rasm_rhino_status_out_of_range,
    mismatched = rasm_rhino_status_mismatched,
    unsupported = rasm_rhino_status_unsupported,
    out_of_memory = rasm_rhino_status_out_of_memory,
    failed = rasm_rhino_status_failed,
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <std::ranges::input_range Range, std::invocable<std::ranges::range_reference_t<Range>> Action>
constexpr auto try_for_each(Range&& elements, Action action) -> std::expected<void, Refusal> {
    return std::ranges::fold_left(std::forward<Range>(elements), std::expected<void, Refusal>{}, [&action](std::expected<void, Refusal> prior, auto&& element) {
        return prior.and_then([&] { return std::invoke(action, std::forward<decltype(element)>(element)); });
    });
}

constexpr auto status_of(const std::expected<void, Refusal>& result) noexcept -> rasm_rhino_status { return result ? rasm_rhino_status_done : static_cast<rasm_rhino_status>(result.error()); }

constexpr auto outcome_of(rasm_rhino_status status) noexcept -> std::expected<void, Refusal> {
    return status == rasm_rhino_status_done ? std::expected<void, Refusal>{} : std::unexpected{status <= rasm_rhino_status_failed ? static_cast<Refusal>(status) : Refusal::failed};
}

template <typename Value>
    requires std::is_trivially_copyable_v<Value>
auto status_of(const std::expected<Value, Refusal>& result, Value& out) noexcept -> rasm_rhino_status {
    return status_of(result.transform([&out](const Value& value) noexcept { out = value; }));
}

template <typename Value, typename Out>
    requires std::same_as<Out, Value*>
auto status_of(const std::expected<std::reference_wrapper<Value>, Refusal>& result, Out& out) noexcept -> rasm_rhino_status {
    return status_of(result.transform([&out](std::reference_wrapper<Value> value) noexcept { out = &value.get(); }));
}

template <typename Owned, typename Out>
    requires std::assignable_from<Out&, Owned*>
auto status_of(std::expected<std::unique_ptr<Owned>, Refusal> result, Out& out) noexcept -> rasm_rhino_status {
    return status_of(std::move(result).transform([&out](std::unique_ptr<Owned> owned) noexcept { out = owned.release(); }));
}

[[noreturn, gnu::cold]] inline auto unreachable_enumerator() noexcept -> void { __builtin_verbose_trap("rasm-rhino", "enumeration value past its cases"); }

}
