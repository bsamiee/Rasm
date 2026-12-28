#include "pyramids.hpp"

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <ranges>
#include <vector>

#include "graphics/imaging/filters/downsampling.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "pyramids.h"

namespace graphics::imaging {

namespace {

using scheduling::every;
using scheduling::greatest_finite;
using scheduling::Plan;
using scheduling::plane;
using scheduling::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto planned(const Imaging_pyramid& pyramid, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr auto longest = 32768U;
    const auto [left, top] = pyramid.origin;
    const auto width = pyramid.extent.x != 0U ? pyramid.extent.x : std::max(request.width, left) - left;
    const auto height = pyramid.extent.y != 0U ? pyramid.extent.y : std::max(request.height, top) - top;
    return every(within("origin.x", left, 0U, longest),
        within("origin.y", top, 0U, longest),
        within("extent.x", width, 1U, longest),
        within("extent.y", height, 1U, longest),
        within("restraint", pyramid.restraint, 0.0, greatest_finite),
        within("ceiling", pyramid.ceiling, 0.0, greatest_finite))
        .transform([&] {
            Plan plan{request, imaging_pyramid_role_level};
            const auto content = plane(scheduling_format_any, width, height);
            const auto picture = plan.required(imaging_pyramid_role_picture, plan.picture(scheduling_format_any));
            const auto wanted = std::views::indices(std::uint32_t{pyramid_level_slots})
                                | std::views::filter([&](std::uint32_t halvings) { return plan.wants(imaging_pyramid_role_level + halvings); })
                                | std::ranges::to<std::vector>();
            const auto levels = wanted | std::views::transform([&](std::uint32_t halvings) {
                return Pyramid_level{.halvings = halvings, .target = plan.result(imaging_pyramid_role_level + halvings, level_of(content, halvings)), .mip = 0U};
            }) | std::ranges::to<std::vector>();
            fill_levels(plan, picture, content, levels, pyramid);
            return plan;
        });
}

}

// --- [INTERFACE]

extern "C" auto imaging_pyramid_plan(const Imaging_pyramid* pyramid, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*pyramid, *request); }, storage, size, refusal);
}

}
