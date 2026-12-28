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
using scheduling::Plan;
using scheduling::sized;
using scheduling::within;
using scheduling::within_limits;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto carried(const imaging_distance_transform& transform, const scheduling_request& request, bool measures) -> std::expected<void, scheduling_refusal> {
    constexpr auto longest = double{std::numeric_limits<std::int16_t>::max()};
    return every(sized(request, longest), within_limits(transform), within("second", transform.second, measures ? 1.0 : 0.0, scheduling::greatest_finite));
}

auto planned(const imaging_distance_transform& transform, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    Plan plan{request, imaging_distance_role_sites};
    return carried(transform, request, plan.wants(imaging_distance_role_field)).transform([&] {
        const auto nearest = Nearest_sites::of(plan, transform, plan.supplied(imaging_distance_role_mask), request.width, request.height);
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
