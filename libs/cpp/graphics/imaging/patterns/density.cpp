#include "density.h"

#include <cstdint>
#include <expected>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"

#pragma clang assume_nonnull begin

namespace graphics::imaging {

namespace {

using scheduling::as_role;
using scheduling::every;
using scheduling::fields_of;
using scheduling::Plan;
using scheduling::plane;
using scheduling::Reach;
using scheduling::Record;
using scheduling::sized;
using scheduling::supplies;
using scheduling::within_limits;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto planned(const imaging_density& density, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto fields = fields_of(density.fields);
    const auto& [paint, cover, matter, frame, sun] = density.picture;
    return every(sized(request),
        supplies(request, imaging_density_role_colors, "colors"),
        within_limits(density.picture, paint, cover, matter.bend_reach, matter.vortex_radius, matter.contrast, matter.bank),
        matter.vortex_radius > 0.0F ? within_limits(density.picture, matter.vortex_arms) : std::expected<void, scheduling_refusal>{},
        fields.fits(imaging_density_role_followed))
        .transform([&] {
            Plan plan{request, imaging_density_role_shown};
            const auto ramp = [&](std::uint32_t role) { return plan.supplied(role, plane(scheduling_format_any, 0U, 0U)); };
            plan.output({.function = "imaging_density_shown"},
                as_role(imaging_density_role_shown, plan.picture()),
                fields.reads(plan,
                    imaging_density_role_followed,
                    {.resources = {ramp(imaging_density_role_colors), ramp(imaging_density_role_glow)}, .records = {Record{density.picture}, Record{density.canvas}}, .reach = {Reach{}}}));
            return plan;
        });
}

}

SCHEDULING_PLAN(imaging_density, imaging_density, density)

}

#pragma clang assume_nonnull end
