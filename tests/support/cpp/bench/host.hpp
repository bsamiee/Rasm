#pragma once

#include <cstdint>
#include <functional>
#include <optional>

#include "bench/reading.hpp"

namespace rasm::bench {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Thermal : std::uint8_t {
    nominal,
    fair,
    serious,
    critical,
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto prepare_host() -> void;

auto thermal_state() noexcept -> std::optional<Thermal>;

auto thread_meter() -> std::function<Reading()>;

auto reset_footprint() noexcept -> void;

auto footprint() noexcept -> Reading;

}
