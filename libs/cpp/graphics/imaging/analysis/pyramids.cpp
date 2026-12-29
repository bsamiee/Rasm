#include "pyramids.hxx"

#include <cstddef>
#include <cstdint>
#include <expected>
#include <ranges>
#include <vector>

#include "graphics/imaging/filters/downsampling.hxx"
#include "graphics/imaging/pixel_format.h"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "pyramids.h"

namespace graphics::imaging {

namespace {

using scheduling::every;
using scheduling::Plan;
using scheduling::plane;
using scheduling::within;
using scheduling::within_limits;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto planned(const imaging_pyramid& pyramid, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto region = region_of(pyramid.region, request.width, request.height);
    const auto [width, height] = region_extent(region);
    return every(within("region.left", region.left, 0, imaging_pixel_maximum_texture_side),
        within("region.top", region.top, 0, imaging_pixel_maximum_texture_side),
        within("region.right", width, 1, imaging_pixel_maximum_texture_side),
        within("region.bottom", height, 1, imaging_pixel_maximum_texture_side),
        within_limits(pyramid))
        .transform([&] {
            Plan plan{request, imaging_pyramid_role_level};
            const auto content = plane(scheduling_format_any, width, height);
            const auto picture = plan.required(imaging_pyramid_role_picture, plan.picture(scheduling_format_any));
            const auto wanted = std::views::indices(std::uint32_t{imaging_pyramid_level_slots})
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

extern "C" auto imaging_pyramid_plan(const imaging_pyramid* pyramid, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*pyramid, *request); }, storage, size, refusal);
}

}
