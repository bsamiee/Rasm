#pragma once

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <initializer_list>
#include <limits>
#include <ranges>
#include <utility>

namespace rasm::bench {

// --- [TYPES] ---------------------------------------------------------------------------

// Quantities from `process_share` on hold a level, folded by its highest value, and each one before it a running total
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

struct Amount {
    Quantity quantity;
    double value;
};

class Reading final {
public:
    constexpr Reading(std::initializer_list<Amount> amounts = {}) noexcept {
        amounts_.fill(std::numeric_limits<double>::quiet_NaN());
        include(amounts);
    }

    static constexpr auto none() noexcept -> Reading {
        Reading empty;
        std::ranges::fill(empty.amounts_ | std::views::take(levels), 0.0);
        return empty;
    }

    constexpr auto operator[](Quantity quantity) const noexcept -> double { return amounts_[std::to_underlying(quantity)]; }

    constexpr auto with(this Reading self, std::initializer_list<Amount> amounts) noexcept -> Reading {
        self.include(amounts);
        return self;
    }

    // Folds one window in, less what reading its two ends cost
    constexpr auto after(this Reading self, const Reading& began, const Reading& ended, const Reading& overhead) noexcept -> Reading {
        std::ranges::for_each(std::views::indices(self.amounts_.size()), [&](std::size_t index) {
            self.amounts_[index] = index < levels ? self.amounts_[index] + (ended.amounts_[index] - began.amounts_[index] - overhead.amounts_[index]) : std::fmax(self.amounts_[index], ended.amounts_[index]);
        });
        return self;
    }

private:
    static constexpr std::size_t levels = std::to_underlying(Quantity::process_share);

    constexpr auto include(std::initializer_list<Amount> amounts) noexcept -> void {
        std::ranges::for_each(amounts, [this](const Amount& amount) { amounts_[std::to_underlying(amount.quantity)] = amount.value; });
    }

    std::array<double, std::to_underlying(Quantity::resident_peak_bytes) + 1U> amounts_{};
};

}
