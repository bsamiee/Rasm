#include "differences.h"

#include <cstddef>
#include <expected>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "pyramids.hxx"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::Plan;
using scheduling::Record;
using scheduling::within_limits;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto planned(const imaging_difference& difference, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return within_limits(difference, difference.reach).transform([&] {
        Plan plan{request, imaging_difference_role_picture};
        const auto any = scheduling::any_size(plan.picture(scheduling_format_any));
        const auto selection = plan.supplied(imaging_difference_role_selection, any);
        const auto seen = [&](imaging_difference_role role, const imaging_difference& settings) {
            const auto motion = role == imaging_difference_role_second ? plan.supplied(imaging_difference_role_motion, any) : scheduling::Resource::none;
            return plan.run({.function = "imaging_difference_seen"},
                plan.picture(scheduling_format_rgba16_float),
                {.resources = {plan.required(role, any), selection, motion}, .records = {Record{settings}}, .reached = scheduling::everywhere});
        };
        auto moved = difference;
        moved.region = region_of(difference.region, request.width, request.height);
        auto still = moved;
        still.alignment = {.rows = {{1.0F, 0.0F}, {0.0F, 1.0F}, {0.0F, 0.0F}}};
        const auto first = seen(imaging_difference_role_first, still);
        const auto second = seen(imaging_difference_role_second, moved);
        const auto reach = 2U * difference.reach + 1U;
        plan.output({.function = "imaging_difference", .weight = static_cast<float>(2U * reach * reach)},
            as_role(imaging_difference_role_picture, plan.picture(scheduling_format_rgba16_float)),
            {.resources = {first, second}, .records = {Record{difference}}});
        return plan;
    });
}

}

extern "C" auto imaging_difference_plan(const imaging_difference* difference, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*difference, *request); }, storage, size, refusal);
}

}
