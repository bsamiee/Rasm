#pragma once

#include <functional>
#include <optional>
#include <span>
#include <string_view>

#include "counters.hpp"
#include "heap.hpp"

namespace bench {

// --- [TYPES] ---------------------------------------------------------------------------

struct Host {
    std::function<void()> describe;
    std::function<std::string_view()> thermal_state{[] static { return std::string_view{}; }};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto thread_counters() -> std::function<Counters()>;

auto process_memory() noexcept -> Counters;

auto reset_footprint() noexcept -> bool;

auto heap_recorder() noexcept -> std::optional<const Heap_recorder&>;

auto run(std::span<char*> arguments, const Host& host, const std::function<void(std::string_view)>& report) -> int;

}
