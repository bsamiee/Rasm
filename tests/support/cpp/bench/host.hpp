#pragma once

#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <optional>
#include <ranges>
#include <span>
#include <string_view>
#include <utility>

namespace bench {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Thermal : std::uint8_t { nominal, fair, serious, critical };

enum class Quantity : std::uint8_t {
    iterations,
    instructions,
    cycles,
    performance_instructions,
    performance_cycles,
    energy_nj,
    branch_misses,
    cache_misses,
    alloc_count,
    alloc_bytes,
    live_bytes,
    lock_contention,
    objc_retain,
    objc_release,
    objc_autorelease,
    objc_msg_send,
    peak_bytes,
    footprint_bytes,
    resident_peak_bytes
};

class Reading final {
public:
    constexpr Reading() noexcept { amounts_.fill(std::numeric_limits<double>::quiet_NaN()); }

    static constexpr auto none() noexcept -> Reading {
        Reading empty;
        std::ranges::transform(
            std::views::indices(empty.amounts_.size()), empty.amounts_.begin(), [](std::size_t index) static noexcept { return peaks(index) ? std::numeric_limits<double>::quiet_NaN() : 0.0; });
        return empty;
    }

    constexpr auto operator[](Quantity quantity) const noexcept -> double { return amounts_[std::to_underlying(quantity)]; }

    constexpr auto with(this Reading self, Quantity quantity, double value) noexcept -> Reading {
        self.amounts_[std::to_underlying(quantity)] = value;
        return self;
    }

    constexpr auto after(this Reading self, const Reading& began, const Reading& ended, const Reading& overhead) noexcept -> Reading {
        std::ranges::transform(std::views::indices(self.amounts_.size()), self.amounts_.begin(), [&](std::size_t index) {
            return peaks(index) ? std::fmax(self.amounts_[index], ended.amounts_[index]) : self.amounts_[index] + (ended.amounts_[index] - began.amounts_[index] - overhead.amounts_[index]);
        });
        return self;
    }

    constexpr auto least(this Reading self, const Reading& other) noexcept -> Reading {
        std::ranges::transform(self.amounts_, other.amounts_, self.amounts_.begin(), [](double held, double read) static noexcept { return std::fmin(held, read); });
        return self;
    }

private:
    static constexpr auto peaks(std::size_t index) noexcept -> bool {
        return std::ranges::contains(std::array{Quantity::peak_bytes, Quantity::footprint_bytes, Quantity::resident_peak_bytes}, static_cast<Quantity>(index));
    }

    std::array<double, magic_enum::enum_count<Quantity>()> amounts_{};
};

struct Host {
    std::function<void()> prepare;
    std::function<std::optional<Thermal>()> thermal{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto thread_meter() -> std::function<Reading()>;

auto reset_footprint() noexcept -> bool;

auto footprint() noexcept -> Reading;

auto run(std::span<char*> arguments, const Host& host, const std::function<void(std::string_view)>& report) noexcept -> int;

}
