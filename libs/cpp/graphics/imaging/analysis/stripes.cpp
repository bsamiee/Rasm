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
#include "structure_tensor.hpp"

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Resource;
using scheduling::within;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto carried(const Imaging_stripes& stripes, bool moves) -> std::expected<void, scheduling_refusal> {
    constexpr auto least = double{std::numeric_limits<float>::min()};
    constexpr auto most = double{std::numeric_limits<float>::max()};
    return within("rows.spacing", double{stripes.rows.spacing}, 2.0, most)
        .and_then([&] { return within("rows.pitch", double{stripes.rows.pitch}, least, most); })
        .and_then([&] { return within("rows.middle", double{stripes.rows.middle}, least, 1.0); })
        .and_then([&] { return within("rows.reach", double{stripes.rows.reach}, 1.0, most); })
        .and_then([&] { return moves ? within("motion.span", std::abs(double{stripes.motion.span}), least, most) : std::expected<void, scheduling_refusal>{}; });
}

auto planned(const Imaging_stripes& stripes, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    Plan plan{request, imaging_stripes_role_stripes};
    return carried(stripes, plan.holds(imaging_stripes_role_motion)).transform([&] {
        const auto supplied = [&](Imaging_stripes_role role) { return plan.supplied(role, plane(scheduling_format_any, request.width, request.height)); };
        const auto outlines = supplied(imaging_stripes_role_outlines);
        const auto measured = [&] {
            return form(plan,
                {{.picture = supplied(imaging_stripes_role_strokes), .source = structure_source_vectors}, {.picture = supplied(imaging_stripes_role_picture)}},
                as_role(imaging_stripes_role_form, plane(scheduling_format_rgba16_float, request.width, request.height)),
                stripes.structure,
                outlines);
        };
        const auto directions = plan.holds(imaging_stripes_role_form) ? supplied(imaging_stripes_role_form) : measured();
        static_cast<void>(imaging::stripes(plan,
            stripes.rows,
            Stripe_grid::over(request.width, request.height, stripes.rows),
            directions,
            supplied(imaging_stripes_role_tone),
            {.outlines = outlines,
                .motion = supplied(imaging_stripes_role_motion),
                .field = stripes.motion,
                .pairs = Stripe_pairs{.stripes = imaging_stripes_role_stripes, .waves = imaging_stripes_role_waves}}));
        return std::move(plan);
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

extern "C" auto imaging_stripes_plan(const Imaging_stripes* stripes, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::imaging::planned(*stripes, *request); }, storage, size, refusal);
}
