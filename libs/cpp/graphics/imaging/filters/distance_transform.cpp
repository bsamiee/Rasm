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
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto carried(const imaging_distance_transform& transform, const scheduling_request& request, bool measures) -> std::expected<void, scheduling_refusal> {
    constexpr auto channels = 15.0;
    constexpr auto longest = double{std::numeric_limits<std::int16_t>::max()};
    return every(within("width", request.width, 1.0, longest),
        within("height", request.height, 1.0, longest),
        within("first", transform.first, 1.0, channels),
        within("second", transform.second, measures ? 1.0 : 0.0, channels),
        within("texel_size.x", transform.texel_size.x, least_normal, greatest_finite),
        within("texel_size.y", transform.texel_size.y, least_normal, greatest_finite));
}

auto planned(const imaging_distance_transform& transform, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    Plan plan{request, imaging_distance_role_sites};
    return carried(transform, request, plan.wants(imaging_distance_role_field)).transform([&] {
        const auto nearest = Nearest_sites::of(plan, transform, plan.supplied(imaging_distance_role_mask), request.width, request.height);
        nearest.labels(plan, as_role(imaging_distance_role_sites, plan.picture(scheduling_format_rgba16_unorm)));
        nearest.field(plan, as_role(imaging_distance_role_field, plan.picture(scheduling_format_rgba32_float)));
        return std::move(plan);
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_distance_plan(const imaging_distance_transform* transform, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept
    -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*transform, *request); }, storage, size, refusal);
}
