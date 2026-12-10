#pragma once

#include <concepts>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <type_traits>
#include <utility>

#include "rhino/runtime/runtime.h"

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

constexpr auto status_of(const std::expected<void, Refusal>& result) noexcept -> rasm_rhino_status { return result ? rasm_rhino_status_done : static_cast<rasm_rhino_status>(result.error()); }

constexpr auto outcome_of(rasm_rhino_status status) noexcept -> std::expected<void, Refusal> {
    if (status == rasm_rhino_status_done) {
        return {};
    }
    return std::unexpected{status <= rasm_rhino_status_failed ? static_cast<Refusal>(status) : Refusal::failed};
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
