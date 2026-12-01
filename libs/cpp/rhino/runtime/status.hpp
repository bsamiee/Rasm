#pragma once

#include <concepts>
#include <cstdint>
#include <expected>
#include <memory>
#include <type_traits>
#include <utility>

#include "rhino/runtime/runtime.h"

namespace rasm::rhino {

// --- [ERRORS] --------------------------------------------------------------------------

enum class Refusal : std::uint8_t {
    Declined = RasmRhinoStatusDeclined,
    Missing = RasmRhinoStatusMissing,
    Invalid = RasmRhinoStatusInvalid,
    Outside = RasmRhinoStatusOutside,
    Mismatched = RasmRhinoStatusMismatched,
    Unsupported = RasmRhinoStatusUnsupported,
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
