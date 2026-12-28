#include "stripes.h"

#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <utility>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "stripes.hpp"
#include "structure_tensor.h"

namespace graphics::imaging {

namespace {

using scheduling::every;
using scheduling::greatest_finite;
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::Resource;
using scheduling::within;
using scheduling::within_limits;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto carried(const imaging_stripes& rows, bool moves) -> std::expected<void, scheduling_refusal> {
    return every(
        within_limits(rows, rows.spacing, rows.pitch, rows.middle, rows.reach), within("course.motion.span", moves ? std::abs(double{rows.course.motion.span}) : 1.0, least_normal, greatest_finite));
}

auto planned(const imaging_stripes& rows, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    constexpr auto motion = std::uint32_t{imaging_stripes_role_guides} + imaging_guide_motion;
    Plan plan{request, imaging_stripes_role_stripes};
    return carried(rows, plan.holds(motion)).transform([&] {
        static_cast<void>(stripes(plan,
            rows,
            Stripe_grid::over(request.width, request.height, rows),
            led(plan, rows, imaging_stripes_role_guides, Resource::none, request.width, request.height),
            plan.supplied(imaging_stripes_role_tone),
            Stripe_pairs{.first = 0U, .stripes = imaging_stripes_role_stripes, .waves = imaging_stripes_role_waves}));
        return std::move(plan);
    });
}

}

// --- [INTERFACE]

extern "C" auto imaging_stripes_plan(const imaging_stripes* rows, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*rows, *request); }, storage, size, refusal);
}

}
