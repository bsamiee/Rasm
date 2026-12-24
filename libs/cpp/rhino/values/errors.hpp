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

// --- [TYPES] ---------------------------------------------------------------------------

enum class Rhino_error : std::uint8_t {
    declined = rhino_status_declined,
    missing = rhino_status_missing,
    invalid = rhino_status_invalid,
    out_of_range = rhino_status_out_of_range,
    mismatched = rhino_status_mismatched,
    circular = rhino_status_circular,
    unsupported = rhino_status_unsupported,
    out_of_memory = rhino_status_out_of_memory,
    failed = rhino_status_failed
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto status_of(Rhino_error refusal) noexcept -> rhino_status {
    switch (refusal) {
    case Rhino_error::declined:
    case Rhino_error::missing:
    case Rhino_error::invalid:
    case Rhino_error::out_of_range:
    case Rhino_error::mismatched:
    case Rhino_error::circular:
    case Rhino_error::unsupported:
    case Rhino_error::out_of_memory:
    case Rhino_error::failed:
        return static_cast<rhino_status>(refusal);
    }
    return rhino_status_failed;
}

constexpr auto status_of(const std::expected<void, Rhino_error>& result) noexcept -> rhino_status { return result ? rhino_status_done : status_of(result.error()); }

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

constexpr auto outcome_of(rhino_status status) noexcept -> std::expected<void, Rhino_error> {
    switch (status) {
    case rhino_status_done:
        return {};
    case rhino_status_declined:
    case rhino_status_missing:
    case rhino_status_invalid:
    case rhino_status_out_of_range:
    case rhino_status_mismatched:
    case rhino_status_circular:
    case rhino_status_unsupported:
    case rhino_status_out_of_memory:
    case rhino_status_failed:
        return std::unexpected{static_cast<Rhino_error>(status)};
    }
    return std::unexpected{Rhino_error::failed};
}

}
