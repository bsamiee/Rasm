#pragma once

#ifdef __linux__
#include <cstdint>
#include <filesystem>
#include <vector>
#endif

#include <string_view>

#include "bench/reading.hpp"

namespace rasm::bench {

// --- [SERVICES] ------------------------------------------------------------------------

class Thread_meter final {
public:
    auto sample() noexcept -> Reading;

#ifdef __linux__
    Thread_meter();
    Thread_meter(Thread_meter&&) = delete;
    auto operator=(Thread_meter&&) -> Thread_meter& = delete;
    ~Thread_meter();

private:
    struct Event {
        Quantity quantity;
        int descriptor;
    };

    struct Package {
        std::filesystem::path path;
        std::uint64_t range;
        std::uint64_t last{};
        std::uint64_t microjoules{};
    };

    std::vector<Event> events_{};
    std::vector<Package> packages_{};
#endif
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto prepare_host() -> void;

auto thermal_state() noexcept -> std::string_view;

auto reset_footprint() noexcept -> void;

auto footprint() noexcept -> Reading;

}
