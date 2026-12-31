#pragma once

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"

#include "sorting.h"

namespace graphics::imaging {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto sorted_rows(scheduling::Plan& plan, scheduling::Resource table, scheduling::Resource keys, const imaging_row_sort& sort, const scheduling_resource& content) -> scheduling::Resource;

}
