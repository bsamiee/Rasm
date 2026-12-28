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

// --- [OPERATIONS] ----------------------------------------------------------------------

auto carried(const Stripes& rows, bool moves) -> std::expected<void, scheduling_refusal> {
    return every(within("spacing", rows.spacing, least_normal, greatest_finite),
        within("pitch", rows.pitch, least_normal, greatest_finite),
        within("middle", rows.middle, least_normal, 1.0),
        within("reach", rows.reach, 1.0, greatest_finite),
        within("course.motion.span", moves ? std::abs(double{rows.course.motion.span}) : 1.0, least_normal, greatest_finite));
}

auto planned(const Stripes& rows, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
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

extern "C" auto imaging_stripes_plan(const Stripes* rows, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*rows, *request); }, storage, size, refusal);
}

}
