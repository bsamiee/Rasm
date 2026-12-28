#pragma once

#include <algorithm>
#include <chrono>
#include <expected>
#include <optional>

#include "rhino/errors.hpp"
#include "rhino/widgets/lists.h"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

struct Clock : std::chrono::steady_clock {
    static auto after(time_point since, double seconds) noexcept -> time_point {
        const std::chrono::duration<double> span{seconds};
        return span < time_point::max() - since ? since + std::chrono::duration_cast<duration>(span) : time_point::max();
    }

    static auto elapsed(time_point since, time_point now) noexcept -> double { return std::chrono::duration<double>(std::max(now - since, duration::zero())).count(); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LISTS]

auto transition_of(const rhino_transition& transition) -> std::expected<rhino_transition, values::Rhino_error>;

// --- [STATES]

auto span_of(const rhino_transition& transition) -> double;

auto progress(const rhino_transition& transition, double duration, Clock::time_point since, Clock::time_point now) -> std::optional<double>;

}
