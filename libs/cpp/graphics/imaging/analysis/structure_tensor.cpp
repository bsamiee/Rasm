#include "structure_tensor.h"

#include <cstddef>
#include <expected>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "structure_tensor.hpp"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::Plan;
using scheduling::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto planned(const imaging_structure& structure, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return every(within("deviation", structure.deviation, 0.0, greatest_finite), within("faint", structure.faint, 0.0, greatest_finite)).transform([&] {
        Plan plan{request, imaging_structure_role_form};
        static_cast<void>(form(plan,
            {{.picture = plan.supplied(imaging_structure_role_strokes), .source = structure_source_vectors},
                {.picture = plan.supplied(imaging_structure_role_positions), .source = structure_source_positions},
                {.picture = plan.supplied(imaging_structure_role_normals)},
                {.picture = plan.supplied(imaging_structure_role_picture)}},
            as_role(imaging_structure_role_form, plan.picture(scheduling_format_rgba16_float)),
            structure,
            plan.supplied(imaging_structure_role_outlines)));
        return plan;
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_structure_plan(const imaging_structure* structure, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*structure, *request); }, storage, size, refusal);
}
