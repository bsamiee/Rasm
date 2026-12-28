#include "differences.h"

#include <cstddef>
#include <expected>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto planned(const imaging_difference& difference, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return within("reach", difference.reach, 0.0, imaging_difference_most_reach).transform([&] {
        Plan plan{request, imaging_difference_role_picture};
        const auto any = plane(scheduling_format_any, request.width, request.height);
        const auto seen = [&](imaging_difference_role role, const imaging_difference& settings) {
            return plan.run({.function = "imaging_difference_seen"},
                plane(scheduling_format_rgba16_float, request.width, request.height),
                {.resources = {plan.required(role, scheduling::any_size(any))}, .records = {Record{settings}}});
        };
        auto whole = difference;
        whole.alignment = {.rows = {{1.0F, 0.0F}, {0.0F, 1.0F}, {0.0F, 0.0F}}};
        const auto first = seen(imaging_difference_role_first, whole);
        const auto second = seen(imaging_difference_role_second, difference);
        const auto reach = 2U * difference.reach + 1U;
        plan.output({.function = "imaging_difference", .weight = static_cast<float>(2U * reach * reach)},
            as_role(imaging_difference_role_picture, plane(scheduling_format_rgba16_float, request.width, request.height)),
            {.resources = {first, second}, .records = {Record{difference}}});
        return plan;
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_difference_plan(const imaging_difference* difference, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*difference, *request); }, storage, size, refusal);
}
