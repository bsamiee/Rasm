#pragma once

#include <functional>
#include <string_view>

#include "bench/reading.hpp"

namespace rasm::bench {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto prepare_host() -> void;

auto thermal_state() noexcept -> std::string_view;

auto thread_meter() -> std::function<Reading()>;

auto reset_footprint() noexcept -> void;

auto footprint() noexcept -> Reading;

}
