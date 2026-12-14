#pragma once

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <limits>
#include <ranges>
#include <utility>

namespace rasm::bench {

// --- [TYPES] ---------------------------------------------------------------------------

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
    process_share,
    peak_bytes,
    footprint_bytes,
    resident_peak_bytes,
};

// --- [MODELS] --------------------------------------------------------------------------

class Reading final {
public:
    constexpr Reading() noexcept { amounts_.fill(std::numeric_limits<double>::quiet_NaN()); }

    static constexpr auto none() noexcept -> Reading {
        Reading empty;
        std::ranges::fill(empty.amounts_ | std::views::take(levels), 0.0);
        return empty;
    }

    constexpr auto operator[](Quantity quantity) const noexcept -> double { return amounts_[std::to_underlying(quantity)]; }

    constexpr auto with(this Reading self, Quantity quantity, double value) noexcept -> Reading {
        self.amounts_[std::to_underlying(quantity)] = value;
        return self;
    }

    constexpr auto after(this Reading self, const Reading& began, const Reading& ended, const Reading& overhead) noexcept -> Reading {
        std::ranges::for_each(std::views::indices(self.amounts_.size()), [&](std::size_t index) {
            self.amounts_[index] =
                index < levels ? self.amounts_[index] + (ended.amounts_[index] - began.amounts_[index] - overhead.amounts_[index]) : std::fmax(self.amounts_[index], ended.amounts_[index]);
        });
        return self;
    }

private:
    static constexpr std::size_t levels = std::to_underlying(Quantity::process_share);

    std::array<double, std::to_underlying(Quantity::resident_peak_bytes) + 1U> amounts_{};
};

}
