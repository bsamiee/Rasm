#pragma once

#include <cstdint>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "ranks.h"

namespace graphics::imaging {

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto rank_table(const imaging_ranks& ranks) -> scheduling_resource { return scheduling::plane(scheduling_format_rgba32_float, static_cast<std::uint32_t>(ranks.count), 1U); }

auto ranked(scheduling::Plan& plan, scheduling::Resource quantities, const scheduling_resource& content, const imaging_ranks& ranks, const scheduling_resource& table) -> scheduling::Resource;

inline auto ranked(scheduling::Plan& plan, scheduling::Resource quantities, const scheduling_resource& content, const imaging_ranks& ranks) -> scheduling::Resource {
    return ranked(plan, quantities, content, ranks, rank_table(ranks));
}

}
