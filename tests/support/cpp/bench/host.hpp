#pragma once

#include <cstdint>

namespace rasm::bench {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Thermal_state : std::uint8_t {
    nominal,
    fair,
    serious,
    critical,
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto thermal_state() noexcept -> Thermal_state;

}
