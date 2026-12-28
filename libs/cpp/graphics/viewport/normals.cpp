#include "normals.h"

#include <cstddef>
#include <expected>
#include <limits>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "view.hpp"

namespace graphics::viewport {

namespace {

using scheduling::as_role;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Record;
using scheduling::within;

constexpr auto endless = std::numeric_limits<double>::infinity();

// --- [OPERATIONS] ----------------------------------------------------------------------

auto planned(const viewport_normal_fit& fit, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return within("reach", double{fit.reach}, 0.0, endless).and_then([&] { return within("samples", fit.samples, 1.0, viewport_normal_most_samples); }).transform([&] {
        Plan plan{request, viewport_normal_role_picture};
        const auto [positions, normals, identities, depths] = surfaces(plan, request);
        plan.output({.function = "viewport_normals_fitted", .weight = 1.0F + static_cast<float>(fit.samples)},
            as_role(viewport_normal_role_picture, plane(scheduling_format_any, request.width, request.height)),
            {.resources = {positions, normals, depths, identities}, .records = {Record{fit}}});
        return plan;
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto viewport_normal_plan(const viewport_normal_fit* fit, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::viewport::planned(*fit, *request); }, storage, size, refusal);
}
