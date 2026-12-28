#pragma once

#include <algorithm>
#include <array>
#include <bit>
#include <limits>

namespace bench {

// --- [VALUES] --------------------------------------------------------------------------

inline constexpr double uncounted = std::numeric_limits<double>::quiet_NaN();

// --- [TYPES] ---------------------------------------------------------------------------

struct Counters {
    double iterations{uncounted};

    double instructions{uncounted};
    double cycles{uncounted};
    double performance_instructions{uncounted};
    double performance_cycles{uncounted};
    double energy_nj{uncounted};
    double branch_misses{uncounted};
    double cache_misses{uncounted};

    double alloc_count{uncounted};
    double alloc_bytes{uncounted};
    double live_bytes{uncounted};
    double peak_bytes{uncounted};
    double lock_contention{uncounted};
    double objc_retain{uncounted};
    double objc_release{uncounted};
    double objc_autorelease{uncounted};
    double objc_msg_send{uncounted};

    double footprint_bytes{uncounted};
    double resident_peak_bytes{uncounted};

    template <typename Step>
    constexpr auto merged(const Counters& other, Step step) const noexcept -> Counters {
        auto held = std::bit_cast<std::array<double, sizeof(Counters) / sizeof(double)>>(*this);
        std::ranges::transform(held, std::bit_cast<decltype(held)>(other), held.begin(), step);
        return std::bit_cast<Counters>(held);
    }
};

}
