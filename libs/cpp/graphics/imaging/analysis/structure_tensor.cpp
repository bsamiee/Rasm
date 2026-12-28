#include "structure_tensor.h"

#include <cstddef>
#include <expected>
#include <limits>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "structure_tensor.hpp"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::Plan;
using scheduling::plane;
using scheduling::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto planned(const imaging_structure& structure, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr auto most = double{std::numeric_limits<float>::max()};
    return within("deviation", structure.deviation, 0.0, most).and_then([&] { return within("faint", structure.faint, 0.0, most); }).transform([&] {
        Plan plan{request, imaging_structure_role_form};
        const auto supplied = [&](imaging_structure_role role) { return plan.supplied(role, plane(scheduling_format_any, request.width, request.height)); };
        static_cast<void>(form(plan,
            {{.picture = supplied(imaging_structure_role_strokes), .source = structure_source_vectors},
                {.picture = supplied(imaging_structure_role_positions), .source = structure_source_positions},
                {.picture = supplied(imaging_structure_role_normals)},
                {.picture = supplied(imaging_structure_role_picture)}},
            as_role(imaging_structure_role_form, plane(scheduling_format_rgba16_float, request.width, request.height)),
            structure,
            supplied(imaging_structure_role_outlines)));
        return plan;
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_structure_plan(const imaging_structure* structure, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*structure, *request); }, storage, size, refusal);
}
