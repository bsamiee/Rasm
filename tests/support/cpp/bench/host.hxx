#pragma once

#include <filesystem>
#include <functional>
#include <optional>
#include <span>
#include <string_view>

#include "counters.hxx"
#include "heap.hxx"

namespace bench {

// --- [TYPES] ---------------------------------------------------------------------------

struct Host {
    std::function<void()> describe;
    std::optional<const Heap_recorder&> recorder{};
    std::function<std::string_view()> thermal_state{[] static { return std::string_view{}; }};
    std::function<std::function<Counters()>()> thread_counters{[] static { return [] static { return Counters{}; }; }};
    std::optional<std::filesystem::path> capture_directory{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto footprint_bytes() noexcept -> double;

auto reset_footprint() noexcept -> bool;

auto run(std::span<char*> arguments, const Host& host, const std::function<void(std::string_view)>& report) -> int;

}
