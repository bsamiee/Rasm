#include "padding.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <expected>
#include <optional>
#include <ranges>
#include <vector>

#include "data/parameters/vectors.h"
#include "graphics/imaging/filters/distance_transform.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"

#include "domain.h"

namespace graphics::imaging {

namespace {

using scheduling::buffer;
using scheduling::each_row;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;
using scheduling::within_limits;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto accepted(const imaging_padding& asked, const scheduling_request& request, const scheduling_resource& whole) -> std::expected<void, scheduling_refusal> {
    constexpr double longest = imaging_relief_side - 1U;
    const auto scaled = [](const imaging_carried_lane& lane, std::uint32_t row) static {
        const bool turns = lane.turn >= imaging_turn_vector_down;
        return every(within("lanes.turn", lane.turn, imaging_turn_none, imaging_turn_axis, row),
            within("lanes.scale", turns ? std::abs(double{lane.scale}) : 1.0, least_normal, greatest_finite, row),
            within("lanes.bias", turns ? lane.bias : 0.0F, -greatest_finite, greatest_finite, row));
    };
    return every(scheduling::sized(request, longest),
        within("width", whole.extent[0], std::max(request.width, 1U), longest),
        within("height", whole.extent[1], std::max(request.height, 1U), longest),
        within("first.x", asked.first.x, 0.0, static_cast<double>(whole.extent[0]) - request.width),
        within("first.y", asked.first.y, 0.0, static_cast<double>(whole.extent[1]) - request.height),
        within_limits(asked),
        scheduling::supplies(request, imaging_padding_role_mask, "mask"),
        scheduling::supplies(request, imaging_padding_role_continuations, "continuations", asked.continuations > 0U),
        scheduling::includes(request.held, imaging_padding_role_far_mask) ? scheduling::finite("beyond", asked.beyond) : std::expected<void, scheduling_refusal>{},
        within("numbers", asked.numbers, imaging_padding_numbers_real, imaging_padding_numbers_unsigned),
        each_row(asked.lanes, scaled));
}

auto planned(const imaging_padding& asked, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto whole = plane(scheduling_format_any, asked.width > 0U ? asked.width : request.width, asked.height > 0U ? asked.height : request.height);
    return accepted(asked, request, whole).transform([&] {
        Plan plan{request, imaging_padding_role_padded};
        const auto passes = [](imaging_padding_numbers numbers) static {
            switch (numbers) {
            case imaging_padding_numbers_real:
                return std::array{"chart_padding", "imaging_chart_continuation"};
            case imaging_padding_numbers_signed:
                return std::array{"chart_padding_integer", "imaging_chart_continuation_integer"};
            case imaging_padding_numbers_unsigned:
                return std::array{"chart_padding_counts", "imaging_chart_continuation_counts"};
            }
            __builtin_verbose_trap("imaging", "Chart planes contain real, signed or unsigned numbers");
        };
        const auto [nearest, continued] = passes(asked.numbers);
        const auto planes = [&](auto select) {
            const auto held = [&](std::uint32_t index) { return plan.wants(imaging_padding_role_padded + index) ? select(index) : Resource::none; };
            return std::views::indices(std::uint32_t{imaging_relief_planes}) | std::views::transform(held) | std::ranges::to<std::vector>();
        };
        const auto sources = [&](imaging_padding_role first) { return planes([&](std::uint32_t index) { return plan.required(first + index, whole); }); };
        const auto sites = [&](Resource mask) { return Nearest_sites::of(plan, texels_above(asked.channel, asked.threshold), mask, whole.extent[0], whole.extent[1]).storage; };
        const auto mask = plan.required(imaging_padding_role_mask, whole);
        const auto here = sites(mask);
        const auto inputs = sources(imaging_padding_role_planes);
        const auto outputs = planes([&](std::uint32_t index) { return plan.result(imaging_padding_role_padded + index, plan.picture()); });
        auto settings = asked;
        settings.width = whole.extent[0];
        settings.height = whole.extent[1];
        plan.update(
            {.function = nearest}, outputs, {.resources = std::views::concat(inputs, std::array{here}) | std::ranges::to<std::vector>(), .records = {Record{settings}}}, scheduling_access_written);
        const auto rows = asked.continuations > 0U ? std::optional{plan.required(imaging_padding_role_continuations, buffer<imaging_continuation>(asked.continuations))} : std::nullopt;
        std::ranges::for_each(rows, [&](Resource links) {
            const bool leaves = plan.holds(imaging_padding_role_far_mask);
            const auto there = leaves ? sites(plan.required(imaging_padding_role_far_mask, whole)) : here;
            const auto far = leaves ? sources(imaging_padding_role_far_planes) : inputs;
            settings.beyond = leaves ? asked.beyond : packed_float2{static_cast<float>(asked.corner.x), static_cast<float>(asked.corner.y)};
            plan.update({.function = continued, .grid = {asked.continuations, 1U, 1U}, .cut = scheduling_axis_flags_all},
                outputs,
                {.resources = std::views::concat(inputs, std::array{mask}, far, std::array{here, links, there}) | std::ranges::to<std::vector>(), .records = {Record{settings}}});
        });
        return plan;
    });
}

}

SCHEDULING_PLAN(imaging_padding, imaging_padding, padding)

}
