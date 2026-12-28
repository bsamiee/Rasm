#include "gain_maps.h"

#include <cstddef>
#include <expected>
#include <vector>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

namespace graphics::imaging {

namespace {

using scheduling::any_size;
using scheduling::around;
using scheduling::as_role;
using scheduling::every;
using scheduling::inside_whole;
using scheduling::Plan;
using scheduling::Reach;
using scheduling::Record;
using scheduling::standing_whole;
using scheduling::supplies;
using scheduling::within_limits;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto planned(const imaging_gain_map& map, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return every(supplies(request, imaging_gain_map_role_standard, "standard"), supplies(request, imaging_gain_map_role_other, "other"), within_limits(map), inside_whole(map, request)).transform([&] {
        Plan plan{request, imaging_gain_map_role_mapped};
        const auto any = plan.picture(scheduling_format_any);
        const bool applied = map.applied != 0U;
        const auto standard = plan.supplied(imaging_gain_map_role_standard, any_size(any));
        const auto other = plan.supplied(imaging_gain_map_role_other, applied ? standing_whole(any_size(any)) : any_size(any));
        plan.output({.function = "imaging_gain_mapped"},
            as_role(imaging_gain_map_role_mapped, any),
            {.resources = {standard, other}, .records = {Record{map}}, .reach = applied ? std::vector{around(1U), Reach{}} : std::vector<Reach>{}});
        return plan;
    });
}

}

// --- [INTERFACE]

extern "C" auto imaging_gain_map_plan(const imaging_gain_map* map, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*map, *request); }, storage, size, refusal);
}

}
