#include "motion_layers.h"

#include <cstddef>
#include <cstdint>
#include <expected>
#include <ranges>
#include <vector>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

namespace graphics::imaging {

namespace {

using scheduling::any_size;
using scheduling::as_role;
using scheduling::listed;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto planned(const imaging_motion_stack& stack, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return within("count", stack.count, 1U, imaging_motion_layer_limit).transform([&] {
        Plan plan{request, imaging_motion_role_joined};
        const auto motion = any_size(plane(scheduling_format_any, request.width, request.height));
        plan.output({.function = "imaging_motion_layers", .weight = static_cast<float>(stack.count)},
            as_role(imaging_motion_role_joined, plane(scheduling_format_rgba32_float, request.width, request.height)),
            {.resources = std::views::indices(stack.count) | std::views::transform([&](std::uint32_t layer) {
                 return plan.required(imaging_motion_role_layer + layer, motion);
             }) | std::ranges::to<std::vector>(),
                .records = {Record{listed(stack.layers, stack.count)}, Record{stack.count}, Record{stack.seconds}}});
        return plan;
    });
}

}

}

// --- [PLANS]

extern "C" auto imaging_motion_layers_plan(const imaging_motion_stack* stack, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*stack, *request); }, storage, size, refusal);
}
