#include "distance_transform.hpp"

#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <utility>

#include "distance_transform.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::includes;
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::sized;
using scheduling::supplies;
using scheduling::within;
using scheduling::within_limits;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto carried(const imaging_distance_transform& transform, const scheduling_request& request, bool measures) -> std::expected<void, scheduling_refusal> {
    constexpr auto longest = double{std::numeric_limits<std::int16_t>::max()};
    const bool antialiased = transform.antialiased != 0U;
    const auto covers = includes(request.held, imaging_distance_role_positions) ? imaging_distance_role_positions : imaging_distance_role_coverage;
    return every(sized(request, longest),
        within_limits(transform),
        within("threshold", transform.threshold, antialiased ? least_normal : -greatest_finite, antialiased ? 1.0 : greatest_finite),
        within("second", transform.second, measures ? 1.0 : 0.0, greatest_finite),
        supplies(request, imaging_distance_role_mask, "mask"),
        supplies(request, covers, "positions", transform.continuations > 0U));
}

auto planned(const imaging_distance_transform& transform, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    Plan plan{request, imaging_distance_role_sites};
    return carried(transform, request, plan.wants(imaging_distance_role_field)).transform([&] {
        const Chart_roles roles{
            .coverage = imaging_distance_role_coverage, .numbers = imaging_distance_role_charts, .positions = imaging_distance_role_positions, .continuations = imaging_distance_role_continuations
        };
        const auto charts = charted(plan, roles, transform.continuations, request);
        const auto nearest = Nearest_sites::of(plan, transform, plan.supplied(imaging_distance_role_mask), request.width, request.height, charts);
        plan.deliver(imaging_distance_role_sites, nearest.labels(plan, as_role(imaging_distance_role_sites, plan.picture(scheduling_format_rgba16_unorm))));
        plan.deliver(imaging_distance_role_field, nearest.field(plan, as_role(imaging_distance_role_field, plan.picture(scheduling_format_rgba32_float))));
        return std::move(plan);
    });
}

}

extern "C" auto imaging_distance_plan(const imaging_distance_transform* transform, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept
    -> std::size_t {
    return scheduling::stated([&] { return planned(*transform, *request); }, storage, size, refusal);
}

}
