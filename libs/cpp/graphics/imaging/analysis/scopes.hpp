#pragma once

#include <span>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "measurement.h"
#include "scopes.h"

namespace graphics::imaging {

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto tally_buffer(const imaging_scope& scope) -> scheduling_resource { return scheduling::buffer(imaging_scope_bytes(scope), true); }

auto tallied(scheduling::Plan& plan, scheduling::Resource picture, scheduling::Resource selection, const imaging_scope& scope, const Sample_region& region, const scheduling_resource& tallies)
    -> scheduling::Resource;

auto drawn(scheduling::Plan& plan, scheduling::Resource tallies, const imaging_scope_drawing& drawing, std::span<const imaging_scope_mark> marks, const scheduling_resource& content)
    -> scheduling::Resource;

}
