#include "stripes.h"

#include <cstddef>
#include <cstdint>
#include <expected>
#include <utility>

#include "graphics/imaging/motion.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "stripes.hxx"
#include "structure_tensor.h"

namespace graphics::imaging {

namespace {

using scheduling::every;
using scheduling::Plan;
using scheduling::Resource;
using scheduling::within_limits;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto planned(const imaging_stripes& rows, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr auto motion = std::uint32_t{imaging_stripes_role_guides} + imaging_guide_motion;
    Plan plan{request, imaging_stripes_role_stripes};
    return every(scheduling::sized(request), within_limits(rows, rows.spacing, rows.pitch, rows.middle, rows.reach), motion_span(rows.course.motion, plan.holds(motion), "course.motion.span"))
        .transform([&] {
            const auto solved = stripes(plan,
                rows,
                Stripe_grid::over(request.width, request.height, rows),
                led(plan, rows, imaging_stripes_role_guides, Resource::none, request.width, request.height),
                plan.supplied(imaging_stripes_role_tone),
                Stripe_pairs{.first = 0U, .stripes = imaging_stripes_role_stripes, .waves = imaging_stripes_role_waves});
            plan.deliver(imaging_stripes_role_stripes, solved.stripes);
            plan.deliver(imaging_stripes_role_waves, solved.waves);
            return std::move(plan);
        });
}

}

// --- [INTERFACE]

extern "C" auto imaging_stripes_plan(const imaging_stripes* rows, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*rows, *request); }, storage, size, refusal);
}

}
