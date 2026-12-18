#pragma once

#include <concepts>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <type_traits>
#include <utility>

#include "rhino/values/errors.h"

namespace rhino::values {

// --- [ERRORS] --------------------------------------------------------------------------

enum class Rhino_error : std::uint8_t {
    declined = static_cast<std::uint8_t>(rhino_status_declined),
    missing = static_cast<std::uint8_t>(rhino_status_missing),
    invalid = static_cast<std::uint8_t>(rhino_status_invalid),
    out_of_range = static_cast<std::uint8_t>(rhino_status_out_of_range),
    mismatched = static_cast<std::uint8_t>(rhino_status_mismatched),
    circular = static_cast<std::uint8_t>(rhino_status_circular),
    unsupported = static_cast<std::uint8_t>(rhino_status_unsupported),
    out_of_memory = static_cast<std::uint8_t>(rhino_status_out_of_memory),
    failed = static_cast<std::uint8_t>(rhino_status_failed)
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto status_of(Rhino_error refusal) noexcept -> rhino_status {
    switch (refusal) {
    case Rhino_error::declined:
        return rhino_status_declined;
    case Rhino_error::missing:
        return rhino_status_missing;
    case Rhino_error::invalid:
        return rhino_status_invalid;
    case Rhino_error::out_of_range:
        return rhino_status_out_of_range;
    case Rhino_error::mismatched:
        return rhino_status_mismatched;
    case Rhino_error::circular:
        return rhino_status_circular;
    case Rhino_error::unsupported:
        return rhino_status_unsupported;
    case Rhino_error::out_of_memory:
        return rhino_status_out_of_memory;
    case Rhino_error::failed:
        return rhino_status_failed;
    }
    return rhino_status_failed;
}

constexpr auto status_of(const std::expected<void, Rhino_error>& result) noexcept -> rhino_status { return result ? rhino_status_done : status_of(result.error()); }

constexpr auto outcome_of(rhino_status status) noexcept -> std::expected<void, Rhino_error> {
    switch (status) {
    case rhino_status_done:
        return {};
    case rhino_status_declined:
        return std::unexpected{Rhino_error::declined};
    case rhino_status_missing:
        return std::unexpected{Rhino_error::missing};
    case rhino_status_invalid:
        return std::unexpected{Rhino_error::invalid};
    case rhino_status_out_of_range:
        return std::unexpected{Rhino_error::out_of_range};
    case rhino_status_mismatched:
        return std::unexpected{Rhino_error::mismatched};
    case rhino_status_circular:
        return std::unexpected{Rhino_error::circular};
    case rhino_status_unsupported:
        return std::unexpected{Rhino_error::unsupported};
    case rhino_status_out_of_memory:
        return std::unexpected{Rhino_error::out_of_memory};
    case rhino_status_failed:
        return std::unexpected{Rhino_error::failed};
    }
    return std::unexpected{Rhino_error::failed};
}

template <typename Value>
    requires std::is_trivially_copyable_v<Value>
constexpr auto status_of(const std::expected<Value, Rhino_error>& result, Value& out) noexcept -> rhino_status {
    return status_of(result.transform([&out](const Value& value) noexcept { out = value; }));
}

template <typename Value, typename Out>
    requires std::assignable_from<Out&, Value*>
constexpr auto status_of(const std::expected<std::reference_wrapper<Value>, Rhino_error>& result, Out& out) noexcept -> rhino_status {
    return status_of(result.transform([&out](std::reference_wrapper<Value> value) noexcept { out = &value.get(); }));
}

template <typename Owned, typename Out>
    requires std::assignable_from<Out&, Owned*>
constexpr auto status_of(std::expected<std::unique_ptr<Owned>, Rhino_error> result, Out& out) noexcept -> rhino_status {
    return status_of(std::move(result).transform([&out](std::unique_ptr<Owned> owned) noexcept { out = owned.release(); }));
}

}
