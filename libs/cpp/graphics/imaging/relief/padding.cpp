#include "padding.h"

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <iterator>
#include <ranges>
#include <utility>
#include <vector>

#include "domain.h"
#include "graphics/imaging/filters/distance_transform.h"
#include "graphics/imaging/filters/distance_transform.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/shading/textures.h"
#include "outlines.h"

using graphics::imaging::Nearest_sites;
using graphics::scheduling::Plan;
using graphics::scheduling::plane;
using graphics::scheduling::Record;
using graphics::scheduling::Resource;
using graphics::scheduling::stated;
using graphics::scheduling::within;

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto laid_out(const imaging_padding& asked, const scheduling_request& request) -> scheduling_resource {
    return plane(scheduling_format_any, asked.width > 0U ? asked.width : request.width, asked.height > 0U ? asked.height : request.height);
}

auto accepted(const imaging_padding& asked, const scheduling_request& request) -> std::expected<void, scheduling_refusal> {
    constexpr double longest = relief_side - 1U;
    const auto whole = laid_out(asked, request);
    return within("width", whole.extent[0], std::max(request.width, 1U), longest)
        .and_then([&] { return within("height", whole.extent[1], std::max(request.height, 1U), longest); })
        .and_then([&] { return within("first.x", asked.first.x, 0.0, whole.extent[0] - request.width); })
        .and_then([&] { return within("first.y", asked.first.y, 0.0, whole.extent[1] - request.height); })
        .and_then([&] { return within("channel", asked.channel, 0.0, 3.0); })
        .and_then([&] { return within("reach", asked.reach, 0.0, relief_side); });
}

constexpr auto kernel_for(imaging_padding_numbers numbers) -> const char* {
    switch (numbers) {
    case imaging_padding_numbers_real:
        return "chart_padding";
    case imaging_padding_numbers_signed:
        return "chart_padding_integer";
    case imaging_padding_numbers_unsigned:
        return "chart_padding_counts";
    }
}

auto padded(const imaging_padding& asked, const scheduling_request& request) -> Plan {
    Plan plan{request, imaging_padding_role_padded};
    const auto whole = laid_out(asked, request);
    const auto picture = plane(scheduling_format_any, request.width, request.height);
    const Chart_padding settings{.first = asked.first, .squared_radius = asked.reach * asked.reach, .kept = asked.kept};
    const imaging_distance_transform covered{
        .threshold = asked.threshold, .first = 1U << asked.channel, .across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_clamp, .texel_size = {.x = 1.0F, .y = 1.0F}
    };
    const auto nearest = Nearest_sites::of(plan, covered, plan.supplied(imaging_padding_role_mask, whole), whole.extent[0], whole.extent[1]);
    const auto bound = [](std::uint32_t slot, Resource resource, scheduling_access access) static {
        return scheduling_argument{.kind = scheduling_argument_kind_texture, .slot = slot, .resource = std::to_underlying(resource), .access = access};
    };
    const auto planes = std::views::indices(std::uint32_t{relief_planes});
    std::vector<scheduling_argument> arguments{{.kind = scheduling_argument_kind_buffer, .slot = 0U, .resource = std::to_underlying(nearest.storage)}};
    std::ranges::transform(planes, std::back_inserter(arguments), [&](std::uint32_t index) {
        const auto role = imaging_padding_role_padded + index;
        return bound(index, plan.wants(role) ? plan.result(role, picture) : Resource::none, scheduling_access_written);
    });
    std::ranges::transform(
        planes, std::back_inserter(arguments), [&](std::uint32_t index) { return bound(relief_planes + index, plan.supplied(imaging_padding_role_planes + index, whole), scheduling_access_read); });
    plan.add({.function = kernel_for(asked.numbers), .grid = {request.width, request.height, 1U}, .cut = scheduling_axis_flags_all}, std::move(arguments), {.records = {Record{settings}}});
    return plan;
}

}

// --- [EXPORTS] -------------------------------------------------------------------------

size_t imaging_padding_plan(
    const imaging_padding* const padding, const scheduling_request* const request, void* _Nullable const storage, const size_t size, scheduling_refusal* _Nullable const refusal) {
    return stated([&] { return accepted(*padding, *request).transform([&] { return padded(*padding, *request); }); }, storage, size, refusal);
}
