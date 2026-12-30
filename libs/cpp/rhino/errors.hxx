#pragma once

#include <cstdint>
#include <expected>

#include "errors.h"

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

constexpr auto status_of(Rhino_error refusal) noexcept -> rhino_status { return refusal < Rhino_error::failed ? static_cast<rhino_status>(refusal) : rhino_status_failed; }

constexpr auto status_of(const std::expected<void, Rhino_error>& result) noexcept -> rhino_status { return result ? rhino_status_done : status_of(result.error()); }

constexpr auto outcome_of(rhino_status status) noexcept -> std::expected<void, Rhino_error> {
    return status == rhino_status_done ? std::expected<void, Rhino_error>{} : std::unexpected{status < rhino_status_failed ? static_cast<Rhino_error>(status) : Rhino_error::failed};
}

}
