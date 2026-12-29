#include "structure_tensor.h"

#include <cstddef>
#include <expected>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "structure_tensor.hxx"

namespace graphics::imaging {

namespace {

using scheduling::Plan;
using scheduling::within_limits;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto planned(const imaging_structure& structure, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return within_limits(structure, structure.deviation, structure.faint).transform([&] {
        Plan plan{request, imaging_structure_role_form};
        const auto guides = plan.holds(imaging_structure_role_strokes) || plan.holds(imaging_structure_role_positions) || plan.holds(imaging_structure_role_normals);
        const auto picture = guides ? plan.supplied(imaging_structure_role_picture) : plan.required(imaging_structure_role_picture, plan.picture(scheduling_format_any));
        plan.deliver(imaging_structure_role_form,
            guided(plan, imaging_structure_role_strokes, picture, plan.picture(scheduling_format_rgba16_float), structure, plan.supplied(imaging_structure_role_outlines)));
        return plan;
    });
}

}

// --- [INTERFACE]

extern "C" auto imaging_structure_plan(const imaging_structure* structure, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*structure, *request); }, storage, size, refusal);
}

}
