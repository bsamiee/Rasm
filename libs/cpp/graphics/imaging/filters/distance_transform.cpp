#include "distance_transform.hpp"

#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <utility>

#include "distance_plan.h"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::Plan;
using scheduling::plane;
using scheduling::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto carried(const imaging_distance_transform& transform, const scheduling_request& request, bool measures) -> std::expected<void, scheduling_refusal> {
    constexpr auto channels = 15.0;
    constexpr auto longest = double{std::numeric_limits<std::int16_t>::max()};
    constexpr auto smallest = double{std::numeric_limits<float>::min()};
    constexpr auto widest = double{std::numeric_limits<float>::max()};
    return within("width", request.width, 1.0, longest)
        .and_then([&] { return within("height", request.height, 1.0, longest); })
        .and_then([&] { return within("first", transform.first, 1.0, channels); })
        .and_then([&] { return within("second", transform.second, measures ? 1.0 : 0.0, channels); })
        .and_then([&] { return within("texel_size.x", double{transform.texel_size.x}, smallest, widest); })
        .and_then([&] { return within("texel_size.y", double{transform.texel_size.y}, smallest, widest); });
}

auto planned(const imaging_distance_transform& transform, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    Plan plan{request, imaging_distance_role_sites};
    return carried(transform, request, plan.wants(imaging_distance_role_field)).transform([&] {
        const auto picture = [&](scheduling_format format) { return plane(format, request.width, request.height); };
        const auto nearest = Nearest_sites::of(plan, transform, plan.supplied(imaging_distance_role_mask, picture(scheduling_format_any)), request.width, request.height);
        nearest.labels(plan, as_role(imaging_distance_role_sites, picture(scheduling_format_rgba16_unorm)));
        nearest.field(plan, as_role(imaging_distance_role_field, picture(scheduling_format_rgba32_float)));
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
