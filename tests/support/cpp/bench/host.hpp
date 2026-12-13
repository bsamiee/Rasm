#pragma once

#include <array>
#include <cstdint>
#include <string_view>

namespace rasm::bench {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Thermal_state : std::uint8_t {
    nominal,
    fair,
    serious,
    critical,
};

// --- [CONSTANTS] -----------------------------------------------------------------------

inline constexpr std::array<std::string_view, 4> thermal_names{"nominal", "fair", "serious", "critical"};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto thermal_state() noexcept -> Thermal_state;

auto record_host_context() -> void;

}
