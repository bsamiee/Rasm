#pragma once

#include <functional>
#include <span>
#include <string_view>

#include "counters.hpp"

namespace bench {

// --- [TYPES] ---------------------------------------------------------------------------

struct Host {
    std::function<void()> describe;
    std::function<std::string_view()> thermal_state{[] static { return std::string_view{}; }};
    std::function<Counters()> thread_counters{[] static { return Counters{}; }};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto footprint_bytes() noexcept -> double;

auto reset_footprint() noexcept -> bool;

auto run(std::span<char*> arguments, const Host& host, const std::function<void(std::string_view)>& report) -> int;

}
