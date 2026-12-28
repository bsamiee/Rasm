#include "stripes.h"

#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <utility>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"
#include "stripes.hpp"

namespace graphics::imaging {

namespace {

using scheduling::Plan;
using scheduling::plane;
using scheduling::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto carried(const imaging_stripe_field& field, bool moves) -> std::expected<void, scheduling_refusal> {
    constexpr auto least = double{std::numeric_limits<float>::min()};
    constexpr auto most = double{std::numeric_limits<float>::max()};
    return within("rows.spacing", field.rows.spacing, least, most)
        .and_then([&] { return within("rows.pitch", field.rows.pitch, least, most); })
        .and_then([&] { return within("rows.middle", field.rows.middle, least, 1.0); })
        .and_then([&] { return within("rows.reach", field.rows.reach, 1.0, most); })
        .and_then([&] { return moves ? within("motion.span", std::abs(double{field.motion.span}), least, most) : std::expected<void, scheduling_refusal>{}; });
}

auto planned(const imaging_stripe_field& field, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    Plan plan{request, imaging_stripes_role_stripes};
    return carried(field, plan.holds(imaging_stripes_role_motion)).transform([&] {
        const auto supplied = [&](imaging_stripes_role role) { return plan.supplied(role, plane(scheduling_format_any, request.width, request.height)); };
        static_cast<void>(imaging::stripes(plan,
            field.rows,
            Stripe_grid::over(request.width, request.height, field.rows),
            supplied(imaging_stripes_role_form),
            supplied(imaging_stripes_role_tone),
            {.outlines = supplied(imaging_stripes_role_outlines),
                .motion = supplied(imaging_stripes_role_motion),
                .field = field.motion,
                .pairs = Stripe_pairs{.stripes = imaging_stripes_role_stripes, .waves = imaging_stripes_role_waves}}));
        return std::move(plan);
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_stripes_plan(const imaging_stripe_field* field, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*field, *request); }, storage, size, refusal);
}
